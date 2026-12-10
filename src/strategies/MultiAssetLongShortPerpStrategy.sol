// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IIndexYieldVault } from "../interfaces/IIndexYieldVault.sol";
import {
    IPerpExecutionCallback,
    IPerpExecutionLane
} from "../interfaces/IPerpExecutionLane.sol";
import { IPriceOracle } from "../interfaces/IPriceOracle.sol";
import { ISwapAdapter } from "../interfaces/ISwapAdapter.sol";
import { BaseAccumulationStrategy, IStrategyToken } from "./BaseAccumulationStrategy.sol";

/// @notice Chain-agnostic multi-asset **Long & Short** curated perpetual strategy.
/// @dev Depositors' `IndexPool` principal never leaves `IndexYieldVault`. Harvested yield funds an
/// isolated perp margin account where the curator can open, hedge, pair-trade, or close **both
/// Long and Short** positions across an immutable allowlist of 1–12 markets—strictly bounded by
/// immutable gross leverage caps, per-asset concentration caps, basis guards, and order premium
/// limits. Keepers can permissionlessly run `emergencyDeleverage()`, `skimProfits()`, and
/// `sweepProfits()`; the curator can never withdraw margin outside `vault`.
contract MultiAssetLongShortPerpStrategy is BaseAccumulationStrategy, IPerpExecutionCallback {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    struct LongShortConfig {
        address indexPool;
        IPriceOracle oracle;
        uint16 maxSlippageBps;
        address curator;
        IPerpExecutionLane lane;
        address fundingToken;
        address rewardToken;
        address spotSwapPool;
        ISwapAdapter spotSwapAdapter;
        bytes swapRoute;
        uint32[] assets;
        uint32 maxGrossLeverageBps;
        /// Permissionless `skimProfits` never leaves gross leverage above this.
        uint32 skimMaxLeverageBps;
        uint32 emergencyLeverageBps;
        uint16 maxAssetNotionalBps;
        uint16 profitSkimBps;
        uint16 maxBasisBps;
        uint16 maxOrderPremiumBps;
        uint16 sweepBountyBps;
        uint64 minOrderNotionalUsd6;
        uint64 minSkimUsd6;
        uint64 actionCooldown;
    }

    uint256 public constant MAX_ASSETS = 12;
    uint32 public constant MIN_ALLOWED_LEV_BPS = 10_000;
    uint32 public constant MAX_ALLOWED_LEV_BPS = 200_000;
    uint16 public constant MAX_PREMIUM_BPS = 1_000;
    uint16 public constant MAX_BASIS_BPS = 2_000;
    uint16 public constant MAX_SWEEP_BOUNTY_BPS = 500;
    uint64 public constant MIN_ACTION_COOLDOWN = 5;
    uint64 public constant MAX_ACTION_COOLDOWN = 1 hours;

    IPerpExecutionLane public immutable lane;
    address public immutable fundingToken;
    uint8 public immutable fundingDecimals;
    address public immutable rewardToken;
    address public immutable spotSwapPool;
    /// `IndexPools` id of `spotSwapPool` (0 when unset).
    uint256 public immutable spotSwapPoolId;
    ISwapAdapter public immutable spotSwapAdapter;

    uint32 public immutable maxGrossLeverageBps;
    uint32 public immutable skimMaxLeverageBps;
    uint32 public immutable emergencyLeverageBps;
    uint16 public immutable maxAssetNotionalBps;
    uint16 public immutable profitSkimBps;
    uint16 public immutable maxBasisBps;
    uint16 public immutable maxOrderPremiumBps;
    uint64 public immutable minOrderNotionalUsd6;
    uint64 public immutable minSkimUsd6;

    uint32[] internal allowedAssets;
    mapping(uint32 asset => bool) public isAllowedAsset;

    address public curator;
    address public nominee;
    uint16 public sweepBountyBps;
    uint64 public actionCooldown;

    uint64 public lastActionTime;
    /// Emergency deleverage has its own cooldown so no other action can lock it out.
    uint64 public lastEmergencyTime;
    uint128 public nextCloid;
    bytes32 public pendingIntentId;
    uint256 public depositedUsd6;
    uint64 public lastDepositTime;

    error NotCurator();
    error NotLane();
    error AssetNotAllowed();
    error InvalidAssets();
    error InvalidLeverageBands();
    error InvalidParams();
    error ZeroEquity();
    error LeverageCapExceeded();
    error AssetCapExceeded();
    error BasisOverheated();
    error InvalidReduceSide();
    error NotEmergency();
    error NothingToSkim();
    error AmountOverflow();
    error CooldownActive();
    error NothingToSweep();
    error ZeroPrice();

    event CuratorNominated(address indexed next);
    event CuratorSet(address indexed next);
    event ActionCooldownSet(uint64 cooldown);
    event SweepBountyLowered(uint16 bountyBps);
    event HarvestFundedPerp(uint256 fundingAmount, uint64 usd6);
    event TradeSubmitted(
        uint32 indexed asset,
        bool isBuy,
        bool reduceOnly,
        bytes32 intentId,
        uint128 cloid,
        uint64 sz,
        uint64 limitPx
    );
    event EmergencyDeleveraged(
        uint32 indexed asset,
        address indexed keeper,
        bytes32 intentId,
        uint64 sz,
        uint64 limitPx
    );
    event ProfitWithdrawn(address indexed caller, uint64 usd6);
    event OrderReceiptRecorded(
        bytes32 indexed intentId,
        uint128 cloid,
        ReceiptStatus status,
        uint64 filledSz,
        uint64 avgPx
    );
    event ProfitsSwept(
        address indexed keeper, uint256 fundingSwept, uint256 rewardSent, uint256 keeperPaid
    );

    constructor(LongShortConfig memory cfg)
        BaseAccumulationStrategy(cfg.indexPool, cfg.oracle, cfg.maxSlippageBps)
    {
        _validateConfig(cfg);
        lane = cfg.lane;
        fundingToken = cfg.fundingToken;
        fundingDecimals = IStrategyToken(cfg.fundingToken).decimals();
        rewardToken = cfg.rewardToken;
        spotSwapPool = cfg.spotSwapPool;
        spotSwapPoolId = _poolId(cfg.spotSwapPool);
        spotSwapAdapter = cfg.spotSwapAdapter;
        if (cfg.swapRoute.length != 0) {
            _initSwapRoute(
                cfg.spotSwapAdapter, cfg.fundingToken, cfg.rewardToken, cfg.swapRoute
            );
        }
        maxGrossLeverageBps = cfg.maxGrossLeverageBps;
        skimMaxLeverageBps = cfg.skimMaxLeverageBps;
        emergencyLeverageBps = cfg.emergencyLeverageBps;
        maxAssetNotionalBps = cfg.maxAssetNotionalBps;
        profitSkimBps = cfg.profitSkimBps;
        maxBasisBps = cfg.maxBasisBps;
        maxOrderPremiumBps = cfg.maxOrderPremiumBps;
        minOrderNotionalUsd6 = cfg.minOrderNotionalUsd6;
        minSkimUsd6 = cfg.minSkimUsd6;
        curator = cfg.curator;
        sweepBountyBps = cfg.sweepBountyBps;
        actionCooldown = cfg.actionCooldown;

        uint256 count = cfg.assets.length;
        if (count == 0) revert InvalidAssets();
        if (count > MAX_ASSETS) revert InvalidAssets();
        for (uint256 i; i < count; i++) {
            uint32 a = cfg.assets[i];
            if (isAllowedAsset[a]) revert InvalidAssets();
            // Reverts on a lane that cannot read this market (for example decimals not set):
            // the emergency path reads every leg, so one unreadable asset would block it.
            cfg.lane.livePosition(a);
            isAllowedAsset[a] = true;
            allowedAssets.push(a);
        }
    }

    modifier onlyCurator() {
        if (msg.sender != curator) revert NotCurator();
        _;
    }

    function outputToken() external view returns (address) {
        return rewardToken;
    }

    function assets() external view returns (uint32[] memory) {
        return allowedAssets;
    }

    function nominateCurator(address next) external onlyCurator {
        nominee = next;
        emit CuratorNominated(next);
    }

    function acceptCurator() external {
        if (msg.sender != nominee) revert NotCurator();
        curator = msg.sender;
        nominee = address(0);
        emit CuratorSet(msg.sender);
    }

    function setActionCooldown(uint64 nextCooldown) external onlyCurator {
        if (nextCooldown < MIN_ACTION_COOLDOWN) revert InvalidParams();
        if (nextCooldown > MAX_ACTION_COOLDOWN) revert InvalidParams();
        actionCooldown = nextCooldown;
        emit ActionCooldownSet(nextCooldown);
    }

    function lowerSweepBounty(uint16 nextBountyBps) external onlyCurator {
        if (nextBountyBps > sweepBountyBps) revert InvalidParams();
        sweepBountyBps = nextBountyBps;
        emit SweepBountyLowered(nextBountyBps);
    }

    function recoverSpot(uint64 usd6, bool toPerp) external nonReentrant onlyCurator {
        if (toPerp) lastDepositTime = uint64(block.timestamp);
        lane.moveSpot(usd6, toPerp);
    }

    /// @notice Called by `IndexYieldVault.harvest()`. Converts harvested shares into
    /// `fundingToken` and deposits isolated margin into `lane`.
    function executeHarvest(
        address[] calldata tokensIn,
        uint256[] calldata amounts,
        bytes calldata
    ) external nonReentrant onlyVault returns (uint256) {
        (address[] memory tokens, uint256[] memory received) = _pullFees(tokensIn, amounts);
        (uint256 fundingAmount, uint256 swappedOut, uint256 swappedUsd) =
            _swapBasketOnPool(poolId, tokens, received, fundingToken);
        if (fundingAmount == 0) revert NothingConverted();
        _enforceSwapFloor(swappedUsd, fundingToken, swappedOut);

        uint64 usd6 = _toUsd6(fundingAmount);
        _forgetLiquidatedMargin();
        fundingToken.safeApproveWithRetry(address(lane), fundingAmount);
        lane.depositMargin(fundingToken, fundingAmount, usd6);
        fundingToken.safeApprove(address(lane), 0);
        lastDepositTime = uint64(block.timestamp);
        depositedUsd6 += usd6;
        emit HarvestFundedPerp(fundingAmount, usd6);
        return 0;
    }

    /// @notice Curator Long/Short trade across any allowlisted market, strictly bounded by
    /// immutable gross leverage cap, per-asset cap, direction-aware basis guard, and max order
    /// premium.
    function trade(uint32 asset, bool isBuy, uint256 notionalUsd6, bool reduceOnly)
        external
        nonReentrant
        onlyCurator
        returns (bytes32 intentId)
    {
        if (!isAllowedAsset[asset]) revert AssetNotAllowed();
        if (_coolingDown(lastActionTime)) revert CooldownActive();
        if (notionalUsd6 < minOrderNotionalUsd6) revert InvalidParams();
        _forgetLiquidatedMargin();

        uint256 orderNtl = notionalUsd6;
        if (reduceOnly) {
            orderNtl = _validateReduceOrder(asset, isBuy, notionalUsd6);
        } else {
            _validateIncreaseOrder(asset, isBuy, notionalUsd6);
        }

        (uint64 limitPx, uint64 sz, uint128 cloid) = (0, 0, 0);
        (intentId, cloid, sz, limitPx) = _submitQuotedOrder(asset, isBuy, orderNtl, reduceOnly);
        emit TradeSubmitted(asset, isBuy, reduceOnly, intentId, cloid, sz, limitPx);
    }

    /// @notice Curator-initiated withdrawal of realized profit strictly back to `address(this)`
    /// (which can only be swept to `vault`), never touching `depositedUsd6` or breaching
    /// `maxGrossLeverageBps`.
    function withdrawProfit(uint64 usd6) external nonReentrant onlyCurator {
        if (_coolingDown(lastActionTime)) revert CooldownActive();
        if (usd6 < minSkimUsd6) revert NothingToSkim();
        _forgetLiquidatedMargin();
        _executeProfitWithdraw(usd6);
    }

    /// @notice Permissionless safety valve: if gross leverage exceeds `emergencyLeverageBps`, any
    /// keeper can force a `reduceOnly` trim of the largest open leg.
    /// @dev The contract picks the leg and uses its own cooldown: a caller-chosen dust leg, or
    /// any other action, would otherwise lock the valve for a full `actionCooldown`.
    function emergencyDeleverage() external nonReentrant returns (bytes32 intentId) {
        if (emergencyLeverageBps == 0) revert NotEmergency();
        if (_coolingDown(lastEmergencyTime)) revert CooldownActive();

        IPerpExecutionLane.MarginState memory margin = lane.marginState();
        uint256 equity =
            margin.accountValueUsd6 > 0 ? uint256(int256(margin.accountValueUsd6)) : 0;
        uint256 portNtl = uint256(margin.ntlPosUsd6);
        uint256 levBps = _leverageBps(equity, portNtl);
        if (levBps <= emergencyLeverageBps) revert NotEmergency();

        (uint32 asset, IPerpExecutionLane.PerpPosition memory pos) = _largestLeg();
        if (pos.szi == 0) revert InvalidReduceSide();
        if (pos.notionalUsd6 == 0) revert InvalidReduceSide();

        uint256 safePortNtl = equity.fullMulDiv(maxGrossLeverageBps, 10_000);
        uint256 excess =
            portNtl > safePortNtl ? portNtl - safePortNtl : uint256(pos.notionalUsd6);
        uint256 trim = excess > uint256(pos.notionalUsd6) ? uint256(pos.notionalUsd6) : excess;
        if (trim < minOrderNotionalUsd6) {
            trim = uint256(pos.notionalUsd6) < minOrderNotionalUsd6
                ? uint256(pos.notionalUsd6)
                : minOrderNotionalUsd6;
        }

        bool isBuy = pos.szi < 0;
        uint64 limitPx;
        uint64 sz;
        (intentId,, sz, limitPx) = _submitQuotedOrder(asset, isBuy, trim, true);
        lastEmergencyTime = uint64(block.timestamp);
        emit EmergencyDeleveraged(asset, msg.sender, intentId, sz, limitPx);
    }

    function _largestLeg()
        internal
        view
        returns (uint32 largest, IPerpExecutionLane.PerpPosition memory pos)
    {
        uint256 count = allowedAssets.length;
        for (uint256 i; i < count; i++) {
            IPerpExecutionLane.PerpPosition memory p = lane.livePosition(allowedAssets[i]);
            if (p.notionalUsd6 > pos.notionalUsd6) {
                pos = p;
                largest = allowedAssets[i];
            }
        }
    }

    function _submitQuotedOrder(uint32 asset, bool isBuy, uint256 notionalUsd6, bool reduceOnly)
        internal
        returns (bytes32 intentId, uint128 cloid, uint64 sz, uint64 limitPx)
    {
        (limitPx, sz) = lane.quoteOrder(asset, notionalUsd6, isBuy, maxOrderPremiumBps);
        if (sz == 0) revert ZeroAmount();
        if (limitPx == 0) revert ZeroPrice();

        lastActionTime = uint64(block.timestamp);
        cloid = ++nextCloid;
        intentId = lane.submitOrder(
            IPerpExecutionLane.PerpOrder({
                asset: asset,
                isBuy: isBuy,
                limitPx: limitPx,
                sz: sz,
                reduceOnly: reduceOnly,
                cloid: cloid
            })
        );
        pendingIntentId = intentId;
    }

    /// @notice Permissionless profit ratchet: withdraws `profitSkimBps` of equity above
    /// `depositedUsd6` whenever free margin is available and post-withdraw gross leverage stays
    /// at or below `skimMaxLeverageBps`.
    /// @dev The share of profit that stays behind is booked into `depositedUsd6`, so repeated
    /// calls cannot skim the same profit again.
    function skimProfits() external nonReentrant returns (uint64 skimmedUsd6) {
        if (_coolingDown(lastActionTime)) revert CooldownActive();
        _forgetLiquidatedMargin();
        IPerpExecutionLane.MarginState memory margin = lane.marginState();
        uint256 equity =
            margin.accountValueUsd6 > 0 ? uint256(int256(margin.accountValueUsd6)) : 0;
        if (equity < depositedUsd6 + minSkimUsd6) revert NothingToSkim();

        uint256 profit = equity - depositedUsd6;
        uint256 minSafeEq = uint256(margin.ntlPosUsd6).fullMulDivUp(10_000, skimMaxLeverageBps);
        if (equity <= minSafeEq) revert NothingToSkim();
        uint256 maxSafe = equity - minSafeEq;

        uint256 skim = profit * profitSkimBps / 10_000;
        if (skim > maxSafe) skim = maxSafe;
        if (skim > uint256(margin.withdrawableUsd6)) skim = uint256(margin.withdrawableUsd6);
        if (skim < minSkimUsd6) revert NothingToSkim();
        if (skim > type(uint64).max) revert AmountOverflow();

        skimmedUsd6 = uint64(skim);
        // Compound in proportion to what was withdrawn, so a clamped skim keeps its split.
        depositedUsd6 += skim * (10_000 - profitSkimBps) / profitSkimBps;
        lastActionTime = uint64(block.timestamp);
        pendingIntentId = bytes32(0);
        lane.withdrawMargin(skimmedUsd6, address(this));
        emit ProfitWithdrawn(msg.sender, skimmedUsd6);
    }

    function onOrderReceipt(
        bytes32 intentId,
        uint128 cloid,
        ReceiptStatus status,
        uint64 filledSz,
        uint64 avgPx
    ) external {
        if (msg.sender != address(lane)) revert NotLane();
        emit OrderReceiptRecorded(intentId, cloid, status, filledSz, avgPx);
        if (intentId == bytes32(0)) return;
        if (intentId != pendingIntentId) return;
        pendingIntentId = bytes32(0);
        lastActionTime = 0;
        lastEmergencyTime = 0;
    }

    function sweepProfits() external returns (uint256 rewardSent, uint256 keeperPaid) {
        return sweepProfits(0, "");
    }

    /// @param swapData Empty for the fixed `swapRoute`. Non-empty only from the curator and only
    /// when no route is fixed (a per-swap aggregator adapter): a caller-chosen route can keep
    /// the whole oracle slippage allowance.
    function sweepProfits(uint256 maxAmount, bytes memory swapData)
        public
        nonReentrant
        returns (uint256 rewardSent, uint256 keeperPaid)
    {
        _checkSwapData(swapData, curator);
        lane.claimWithdrawn(fundingToken, address(this));
        uint256 available = fundingToken.balanceOf(address(this));
        if (maxAmount != 0) {
            if (maxAmount < available) {
                if (_toUsd6(maxAmount) < minSkimUsd6) revert InvalidParams();
                available = maxAmount;
            }
        }
        if (available == 0) revert NothingToSweep();

        uint256 outAmount = _convertProfit(available, swapData);
        if (outAmount == 0) revert NothingConverted();

        keeperPaid = outAmount * sweepBountyBps / 10_000;
        if (keeperPaid != 0) rewardToken.safeTransfer(msg.sender, keeperPaid);

        rewardSent = outAmount - keeperPaid;
        rewardToken.safeTransfer(vault, rewardSent);
        IIndexYieldVault(vault).syncRewards();
        emit ProfitsSwept(msg.sender, available, rewardSent, keeperPaid);
    }

    function isBasisOverheated(uint32 asset, bool isBuy) public view returns (bool) {
        IPerpExecutionLane.PerpPrices memory px = lane.prices(asset);
        if (px.markPxWad == 0) revert ZeroPrice();
        if (px.oraclePxWad == 0) revert ZeroPrice();
        if (isBuy) {
            if (px.markPxWad <= px.oraclePxWad) return false;
            return (px.markPxWad - px.oraclePxWad) * 10_000 > px.oraclePxWad * maxBasisBps;
        }
        if (px.oraclePxWad <= px.markPxWad) return false;
        return (px.oraclePxWad - px.markPxWad) * 10_000 > px.oraclePxWad * maxBasisBps;
    }

    function _validateIncreaseOrder(uint32 asset, bool isBuy, uint256 notionalUsd6)
        internal
        view
    {
        if (isBasisOverheated(asset, isBuy)) revert BasisOverheated();
        IPerpExecutionLane.MarginState memory margin = lane.marginState();
        if (margin.accountValueUsd6 <= 0) revert ZeroEquity();
        uint256 equity = uint256(int256(margin.accountValueUsd6));
        uint256 maxPortNtl = equity.fullMulDiv(maxGrossLeverageBps, 10_000);
        uint256 maxSingleNtl = maxPortNtl.fullMulDiv(maxAssetNotionalBps, 10_000);

        IPerpExecutionLane.PerpPosition memory pos = lane.livePosition(asset);
        uint256 curAssetNtl = uint256(pos.notionalUsd6);
        bool reducesOpposite = _reducesOpposite(pos.szi, isBuy);

        uint256 nextAssetNtl;
        uint256 nextPortNtl;
        if (reducesOpposite) {
            if (notionalUsd6 <= curAssetNtl) {
                nextAssetNtl = curAssetNtl - notionalUsd6;
                nextPortNtl = uint256(margin.ntlPosUsd6) > notionalUsd6
                    ? uint256(margin.ntlPosUsd6) - notionalUsd6
                    : 0;
            } else {
                nextAssetNtl = notionalUsd6 - curAssetNtl;
                uint256 baseOther = uint256(margin.ntlPosUsd6) > curAssetNtl
                    ? uint256(margin.ntlPosUsd6) - curAssetNtl
                    : 0;
                nextPortNtl = baseOther + nextAssetNtl;
            }
        } else {
            nextAssetNtl = curAssetNtl + notionalUsd6;
            nextPortNtl = uint256(margin.ntlPosUsd6) + notionalUsd6;
        }

        if (nextPortNtl > maxPortNtl) revert LeverageCapExceeded();
        if (nextAssetNtl > maxSingleNtl) revert AssetCapExceeded();
    }

    function _validateReduceOrder(uint32 asset, bool isBuy, uint256 notionalUsd6)
        internal
        view
        returns (uint256 clamped)
    {
        IPerpExecutionLane.PerpPosition memory pos = lane.livePosition(asset);
        if (pos.szi == 0) revert InvalidReduceSide();
        if (pos.szi > 0) {
            if (isBuy) revert InvalidReduceSide();
        } else {
            if (!isBuy) revert InvalidReduceSide();
        }
        uint256 curNtl = uint256(pos.notionalUsd6);
        if (curNtl == 0) revert InvalidReduceSide();
        clamped = notionalUsd6 > curNtl ? curNtl : notionalUsd6;
    }

    function _executeProfitWithdraw(uint64 usd6) internal {
        IPerpExecutionLane.MarginState memory margin = lane.marginState();
        uint256 equity =
            margin.accountValueUsd6 > 0 ? uint256(int256(margin.accountValueUsd6)) : 0;
        if (equity < depositedUsd6 + uint256(usd6)) revert NothingToSkim();
        if (uint256(usd6) > uint256(margin.withdrawableUsd6)) revert NothingToSkim();
        uint256 postEq = equity - uint256(usd6);
        if (uint256(margin.ntlPosUsd6) * 10_000 > postEq * maxGrossLeverageBps) {
            revert LeverageCapExceeded();
        }
        lastActionTime = uint64(block.timestamp);
        pendingIntentId = bytes32(0);
        lane.withdrawMargin(usd6, address(this));
        emit ProfitWithdrawn(msg.sender, usd6);
    }

    function _convertProfit(uint256 available, bytes memory swapData)
        internal
        returns (uint256 outAmount)
    {
        if (rewardToken == fundingToken) return available;
        uint256 usdVal = oracle.valueUsd(fundingToken, available);
        if (address(spotSwapAdapter) != address(0)) {
            if (swapData.length == 0) swapData = swapRoute;
            uint256 minOut = _minOutputFromUsd(usdVal, rewardToken);
            return _swapViaAdapter(
                spotSwapAdapter, fundingToken, rewardToken, available, minOut, swapData
            );
        }
        outAmount = _swapExactIn(spotSwapPoolId, fundingToken, rewardToken, available);
        _enforceOracleFloor(usdVal, rewardToken, outAmount);
    }

    function _forgetLiquidatedMargin() internal {
        if (block.timestamp < uint256(lastDepositTime) + uint256(actionCooldown)) return;
        IPerpExecutionLane.MarginState memory margin = lane.marginState();
        if (margin.ntlPosUsd6 != 0) return;
        uint256 equity =
            margin.accountValueUsd6 > 0 ? uint256(int256(margin.accountValueUsd6)) : 0;
        if (equity < depositedUsd6) depositedUsd6 = equity;
    }

    function _coolingDown(uint64 last) internal view returns (bool) {
        if (last == 0) return false;
        return block.timestamp < uint256(last) + uint256(actionCooldown);
    }

    function _reducesOpposite(int64 szi, bool isBuy) internal pure returns (bool) {
        if (szi > 0) return !isBuy;
        if (szi < 0) return isBuy;
        return false;
    }

    function _leverageBps(uint256 equity, uint256 ntl) internal pure returns (uint256) {
        if (equity != 0) return ntl.fullMulDiv(10_000, equity);
        if (ntl != 0) return type(uint256).max;
        return 0;
    }

    function _toUsd6(uint256 amount) internal view returns (uint64) {
        uint256 scaled = fundingDecimals >= 6
            ? amount / (10 ** (fundingDecimals - 6))
            : amount * (10 ** (6 - fundingDecimals));
        if (scaled > type(uint64).max) revert AmountOverflow();
        return uint64(scaled);
    }

    function _validateConfig(LongShortConfig memory cfg) internal pure {
        if (cfg.curator == address(0)) revert ZeroAddress();
        if (address(cfg.lane) == address(0)) revert ZeroAddress();
        if (cfg.fundingToken == address(0)) revert ZeroAddress();
        if (cfg.rewardToken == address(0)) revert ZeroAddress();
        if (cfg.rewardToken != cfg.fundingToken) {
            bool hasPool = cfg.spotSwapPool != address(0);
            bool hasAdapter = address(cfg.spotSwapAdapter) != address(0);
            if (!hasPool) {
                if (!hasAdapter) revert ZeroAddress();
            }
            if (hasPool) {
                if (hasAdapter) revert InvalidParams();
            }
        }
        if (cfg.actionCooldown < MIN_ACTION_COOLDOWN) revert InvalidParams();
        if (cfg.actionCooldown > MAX_ACTION_COOLDOWN) revert InvalidParams();
        if (cfg.maxGrossLeverageBps < MIN_ALLOWED_LEV_BPS) revert InvalidLeverageBands();
        if (cfg.maxGrossLeverageBps > MAX_ALLOWED_LEV_BPS) revert InvalidLeverageBands();
        if (cfg.skimMaxLeverageBps == 0) revert InvalidLeverageBands();
        if (cfg.skimMaxLeverageBps >= cfg.maxGrossLeverageBps) revert InvalidLeverageBands();
        if (cfg.emergencyLeverageBps != 0) {
            if (cfg.emergencyLeverageBps < cfg.maxGrossLeverageBps) {
                revert InvalidLeverageBands();
            }
            if (cfg.emergencyLeverageBps > MAX_ALLOWED_LEV_BPS) revert InvalidLeverageBands();
        }
        if (cfg.maxAssetNotionalBps == 0) revert InvalidParams();
        if (cfg.maxAssetNotionalBps > 10_000) revert InvalidParams();
        if (cfg.profitSkimBps == 0) revert InvalidParams();
        if (cfg.profitSkimBps > 10_000) revert InvalidParams();
        if (cfg.maxBasisBps > MAX_BASIS_BPS) revert InvalidParams();
        if (cfg.maxOrderPremiumBps > MAX_PREMIUM_BPS) revert InvalidParams();
        if (cfg.sweepBountyBps > MAX_SWEEP_BOUNTY_BPS) revert InvalidParams();
        if (cfg.minOrderNotionalUsd6 == 0) revert InvalidParams();
        if (cfg.minSkimUsd6 == 0) revert InvalidParams();
    }
}
