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

/// @notice Chain-agnostic multi-asset **single-direction** (Long-only OR Short-only) perpetual
/// ratchet strategy over an allowlisted basket of 2–8 markets.
/// @dev Depositors' `IndexPool` principal never touches perp margin. Direction (`isLong`) and the
/// asset universe (`assets[]`) are permanently immutable; the curator may tune basket weights
/// within `maxAssetWeightBps`, while permissionless keepers execute per-asset target rebalances,
/// portfolio margin defense, emergency deleverage, and profit skims/sweeps.
contract MultiAssetDirectionalPerpStrategy is BaseAccumulationStrategy, IPerpExecutionCallback {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    enum ActionKind {
        NONE,
        OPEN_OR_SCALE_IN,
        WEIGHT_TRIM,
        PROFIT_TRIM,
        PROFIT_WITHDRAW,
        DELEVERAGE
    }

    struct AssetPlan {
        ActionKind kind;
        uint256 orderNotionalUsd6;
        uint64 withdrawUsd6;
        uint256 portfolioLevBps;
    }

    struct DirectionalConfig {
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
        bool isLong;
        uint32[] assets;
        uint16[] targetWeightsBps;
        uint16 maxAssetWeightBps;
        uint32 minLeverageBps;
        uint32 targetLeverageBps;
        uint32 maxLeverageBps;
        uint32 emergencyLeverageBps;
        uint16 profitSkimBps;
        uint16 maxBasisBps;
        uint16 maxOrderPremiumBps;
        uint16 sweepBountyBps;
        uint64 minOrderNotionalUsd6;
        uint64 minSkimUsd6;
        uint64 actionCooldown;
    }

    uint256 public constant MIN_ASSETS = 2;
    uint256 public constant MAX_ASSETS = 8;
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
    bool public immutable isLong;
    uint16 public immutable maxAssetWeightBps;

    uint32 public immutable minLeverageBps;
    uint32 public immutable targetLeverageBps;
    uint32 public immutable maxLeverageBps;
    uint32 public immutable emergencyLeverageBps;
    uint16 public immutable profitSkimBps;
    uint16 public immutable maxBasisBps;
    uint16 public immutable maxOrderPremiumBps;
    uint64 public immutable minOrderNotionalUsd6;
    uint64 public immutable minSkimUsd6;

    uint32[] internal allowedAssets;
    mapping(uint32 asset => bool) public isAllowedAsset;
    mapping(uint32 asset => uint16) public weightBps;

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
    error InvalidWeights();
    error InvalidLeverageBands();
    error InvalidParams();
    error AmountOverflow();
    error CooldownActive();
    error NoActionNeeded();
    error NothingToSweep();
    error ZeroPrice();

    event CuratorNominated(address indexed next);
    event CuratorSet(address indexed next);
    event WeightsUpdated(uint16[] weightsBps);
    event ActionCooldownSet(uint64 cooldown);
    event SweepBountyLowered(uint16 bountyBps);
    event HarvestFundedPerp(uint256 fundingAmount, uint64 usd6);
    event AssetActionExecuted(
        uint32 indexed asset,
        ActionKind indexed kind,
        bytes32 intentId,
        uint128 cloid,
        uint64 amountOrSize,
        uint64 px
    );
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

    constructor(DirectionalConfig memory cfg)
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
        isLong = cfg.isLong;
        maxAssetWeightBps = cfg.maxAssetWeightBps;
        minLeverageBps = cfg.minLeverageBps;
        targetLeverageBps = cfg.targetLeverageBps;
        maxLeverageBps = cfg.maxLeverageBps;
        emergencyLeverageBps = cfg.emergencyLeverageBps;
        profitSkimBps = cfg.profitSkimBps;
        maxBasisBps = cfg.maxBasisBps;
        maxOrderPremiumBps = cfg.maxOrderPremiumBps;
        minOrderNotionalUsd6 = cfg.minOrderNotionalUsd6;
        minSkimUsd6 = cfg.minSkimUsd6;
        curator = cfg.curator;
        sweepBountyBps = cfg.sweepBountyBps;
        actionCooldown = cfg.actionCooldown;

        _initAssets(cfg.assets, cfg.targetWeightsBps, cfg.maxAssetWeightBps);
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

    /// @notice Updates target basket weights across the immutable asset list (each `<=
    /// maxAssetWeightBps`, summing to `10_000`). Direction `isLong` can never change.
    function setTargetWeights(uint16[] calldata nextWeightsBps) external onlyCurator {
        uint256 count = allowedAssets.length;
        if (nextWeightsBps.length != count) revert InvalidWeights();
        uint256 sum;
        for (uint256 i; i < count; i++) {
            uint16 w = nextWeightsBps[i];
            if (w > maxAssetWeightBps) revert InvalidWeights();
            sum += w;
            weightBps[allowedAssets[i]] = w;
        }
        if (sum != 10_000) revert InvalidWeights();
        emit WeightsUpdated(nextWeightsBps);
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
    /// `fundingToken` and deposits isolated margin into `lane`. Keepers then call
    /// `rebalanceAsset(asset)` per market to allocate across the basket.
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

    /// @notice Permissionless per-asset rebalance tick handling emergency deleverage, profit
    /// skims, weight trims, and basis-guarded scale-ins in the locked `isLong` direction.
    /// @dev Above `emergencyLeverageBps` the `asset` argument is ignored and the largest leg is
    /// trimmed, on a cooldown separate from every other action.
    function rebalanceAsset(uint32 asset) external nonReentrant returns (ActionKind executed) {
        if (!isAllowedAsset[asset]) revert AssetNotAllowed();
        _forgetLiquidatedMargin();
        if (_isEmergency()) {
            // The contract picks the leg: a caller-chosen dust leg would use up the cooldown
            // and leave the large one untouched.
            if (_coolingDown(lastEmergencyTime)) revert CooldownActive();
            asset = _largestLeg();
        } else if (_coolingDown(lastActionTime)) {
            revert CooldownActive();
        }

        AssetPlan memory plan = planAssetAction(asset);
        if (plan.kind == ActionKind.NONE) revert NoActionNeeded();
        if (!_executeAssetPlan(asset, plan)) revert NoActionNeeded();
        return plan.kind;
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

    /// @notice Sweeps withdrawn profits into `IndexYieldVault` (optionally converting to
    /// `rewardToken` via `spotSwapPool` or `spotSwapAdapter` under `IPriceOracle` bounds).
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

    /// @notice Evaluates the next deterministic action for `asset` given live portfolio margin.
    function planAssetAction(uint32 asset) public view returns (AssetPlan memory plan) {
        if (!isAllowedAsset[asset]) revert AssetNotAllowed();
        IPerpExecutionLane.MarginState memory margin = lane.marginState();
        uint256 equity =
            margin.accountValueUsd6 > 0 ? uint256(int256(margin.accountValueUsd6)) : 0;
        uint256 portNtl = uint256(margin.ntlPosUsd6);
        uint256 levBps = _leverageBps(equity, portNtl);
        plan.portfolioLevBps = levBps;

        uint256 assetNtl = uint256(lane.livePosition(asset).notionalUsd6);
        uint256 targetPortNtl = equity.fullMulDiv(targetLeverageBps, 10_000);
        uint256 targetAssetNtl = targetPortNtl.fullMulDiv(weightBps[asset], 10_000);

        if (emergencyLeverageBps != 0) {
            if (levBps > emergencyLeverageBps) {
                return _planDeleverage(assetNtl, targetAssetNtl, levBps);
            }
        }
        if (portNtl != 0) {
            if (levBps < minLeverageBps) {
                if (equity >= depositedUsd6 + minSkimUsd6) {
                    // A profit too small to skim must not block the trim and scale-in below.
                    AssetPlan memory skimPlan = _planProfitRatchet(
                        equity, portNtl, assetNtl, margin.withdrawableUsd6, levBps
                    );
                    if (skimPlan.kind != ActionKind.NONE) return skimPlan;
                }
            }
        }
        // Trim only what is above both the asset's target and its weight share of the live
        // book. The share test alone would sell a leg that was filled before the others; the
        // target test alone would sell an on-weight basket in every drawdown, because falling
        // equity lowers the target without changing shares.
        uint256 weightCapNtl = portNtl.fullMulDiv(weightBps[asset], 10_000);
        if (weightCapNtl < targetAssetNtl) weightCapNtl = targetAssetNtl;
        if (assetNtl > weightCapNtl) {
            uint256 trim = assetNtl - weightCapNtl;
            if (trim >= minOrderNotionalUsd6) {
                plan.kind = ActionKind.WEIGHT_TRIM;
                plan.orderNotionalUsd6 = trim;
                return plan;
            }
        }
        if (levBps >= maxLeverageBps) return plan;
        return _planAssetScaleIn(asset, equity, portNtl, assetNtl, targetAssetNtl, levBps);
    }

    function isBasisOverheated(uint32 asset) public view returns (bool) {
        IPerpExecutionLane.PerpPrices memory px = lane.prices(asset);
        if (px.markPxWad == 0) revert ZeroPrice();
        if (px.oraclePxWad == 0) revert ZeroPrice();
        if (isLong) {
            if (px.markPxWad <= px.oraclePxWad) return false;
            return (px.markPxWad - px.oraclePxWad) * 10_000 > px.oraclePxWad * maxBasisBps;
        }
        if (px.oraclePxWad <= px.markPxWad) return false;
        return (px.oraclePxWad - px.markPxWad) * 10_000 > px.oraclePxWad * maxBasisBps;
    }

    function _planDeleverage(uint256 assetNtl, uint256 targetAssetNtl, uint256 levBps)
        internal
        view
        returns (AssetPlan memory plan)
    {
        plan.portfolioLevBps = levBps;
        if (assetNtl == 0) return plan;
        uint256 trim = assetNtl > targetAssetNtl ? assetNtl - targetAssetNtl : assetNtl / 2;
        if (trim < minOrderNotionalUsd6) {
            trim = assetNtl < minOrderNotionalUsd6 ? assetNtl : minOrderNotionalUsd6;
        }
        plan.kind = ActionKind.DELEVERAGE;
        plan.orderNotionalUsd6 = trim;
    }

    function _planProfitRatchet(
        uint256 equity,
        uint256 portNtl,
        uint256 assetNtl,
        uint64 freeWithdrawable,
        uint256 levBps
    ) internal view returns (AssetPlan memory plan) {
        plan.portfolioLevBps = levBps;
        uint256 neededEq = portNtl.fullMulDiv(10_000, targetLeverageBps);
        if (equity <= neededEq) return plan;
        uint256 skim = (equity - neededEq) * profitSkimBps / 10_000;
        uint256 profit = equity - depositedUsd6;
        if (skim > profit) skim = profit;
        if (skim < minSkimUsd6) return plan;
        if (skim > type(uint64).max) revert AmountOverflow();

        if (uint256(freeWithdrawable) >= minSkimUsd6) {
            if (skim > uint256(freeWithdrawable)) skim = uint256(freeWithdrawable);
            plan.kind = ActionKind.PROFIT_WITHDRAW;
            plan.withdrawUsd6 = uint64(skim);
            return plan;
        }
        if (assetNtl == 0) return plan;
        uint256 shortfall = uint256(minSkimUsd6) - uint256(freeWithdrawable);
        uint256 trim = shortfall.fullMulDiv(targetLeverageBps, 10_000);
        if (trim < minOrderNotionalUsd6) trim = minOrderNotionalUsd6;
        if (trim > assetNtl) trim = assetNtl;
        plan.kind = ActionKind.PROFIT_TRIM;
        plan.orderNotionalUsd6 = trim;
    }

    function _planAssetScaleIn(
        uint32 asset,
        uint256 equity,
        uint256 portNtl,
        uint256 assetNtl,
        uint256 targetAssetNtl,
        uint256 levBps
    ) internal view returns (AssetPlan memory plan) {
        plan.portfolioLevBps = levBps;
        if (targetAssetNtl <= assetNtl) return plan;
        if (isBasisOverheated(asset)) return plan;
        uint256 addNtl = targetAssetNtl - assetNtl;
        uint256 maxPortNtl = equity.fullMulDiv(maxLeverageBps, 10_000);
        if (portNtl >= maxPortNtl) return plan;
        uint256 room = maxPortNtl - portNtl;
        if (addNtl > room) addNtl = room;
        if (addNtl < minOrderNotionalUsd6) return plan;
        plan.kind = ActionKind.OPEN_OR_SCALE_IN;
        plan.orderNotionalUsd6 = addNtl;
    }

    function _executeAssetPlan(uint32 asset, AssetPlan memory plan) internal returns (bool) {
        if (plan.kind == ActionKind.PROFIT_WITHDRAW) {
            lastActionTime = uint64(block.timestamp);
            pendingIntentId = bytes32(0);
            lane.withdrawMargin(plan.withdrawUsd6, address(this));
            emit AssetActionExecuted(asset, plan.kind, bytes32(0), 0, plan.withdrawUsd6, 0);
            return true;
        }
        bool reduceOnly = plan.kind != ActionKind.OPEN_OR_SCALE_IN;
        bool isBuy = reduceOnly ? !isLong : isLong;
        (uint64 limitPx, uint64 sz) =
            lane.quoteOrder(asset, plan.orderNotionalUsd6, isBuy, maxOrderPremiumBps);
        if (sz == 0) return false;
        if (limitPx == 0) return false;
        lastActionTime = uint64(block.timestamp);
        if (plan.kind == ActionKind.DELEVERAGE) lastEmergencyTime = uint64(block.timestamp);

        uint128 cloid = ++nextCloid;
        bytes32 intentId = lane.submitOrder(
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
        emit AssetActionExecuted(asset, plan.kind, intentId, cloid, sz, limitPx);
        return true;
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

    function _isEmergency() internal view returns (bool) {
        if (emergencyLeverageBps == 0) return false;
        IPerpExecutionLane.MarginState memory margin = lane.marginState();
        uint256 equity =
            margin.accountValueUsd6 > 0 ? uint256(int256(margin.accountValueUsd6)) : 0;
        return _leverageBps(equity, uint256(margin.ntlPosUsd6)) > emergencyLeverageBps;
    }

    function _largestLeg() internal view returns (uint32 largest) {
        uint256 count = allowedAssets.length;
        uint256 best;
        largest = allowedAssets[0];
        for (uint256 i; i < count; i++) {
            uint256 ntl = uint256(lane.livePosition(allowedAssets[i]).notionalUsd6);
            if (ntl > best) {
                best = ntl;
                largest = allowedAssets[i];
            }
        }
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

    function _initAssets(uint32[] memory list, uint16[] memory weights, uint16 maxW) internal {
        uint256 count = list.length;
        if (count < MIN_ASSETS) revert InvalidAssets();
        if (count > MAX_ASSETS) revert InvalidAssets();
        if (weights.length != count) revert InvalidWeights();
        uint256 sum;
        for (uint256 i; i < count; i++) {
            uint32 a = list[i];
            if (isAllowedAsset[a]) revert InvalidAssets();
            if (weights[i] > maxW) revert InvalidWeights();
            // Reverts on a lane that cannot read this market (for example decimals not set):
            // the emergency path reads every leg, so one unreadable asset would block it.
            lane.livePosition(a);
            isAllowedAsset[a] = true;
            weightBps[a] = weights[i];
            allowedAssets.push(a);
            sum += weights[i];
        }
        if (sum != 10_000) revert InvalidWeights();
    }

    function _validateConfig(DirectionalConfig memory cfg) internal pure {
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
        if (cfg.maxAssetWeightBps == 0) revert InvalidWeights();
        if (cfg.maxAssetWeightBps > 10_000) revert InvalidWeights();
        if (cfg.actionCooldown < MIN_ACTION_COOLDOWN) revert InvalidParams();
        if (cfg.actionCooldown > MAX_ACTION_COOLDOWN) revert InvalidParams();
        if (cfg.minLeverageBps < MIN_ALLOWED_LEV_BPS) revert InvalidLeverageBands();
        if (cfg.targetLeverageBps <= cfg.minLeverageBps) revert InvalidLeverageBands();
        if (cfg.maxLeverageBps <= cfg.targetLeverageBps) revert InvalidLeverageBands();
        if (cfg.maxLeverageBps > MAX_ALLOWED_LEV_BPS) revert InvalidLeverageBands();
        if (cfg.emergencyLeverageBps != 0) {
            if (cfg.emergencyLeverageBps < cfg.maxLeverageBps) revert InvalidLeverageBands();
            if (cfg.emergencyLeverageBps > MAX_ALLOWED_LEV_BPS) revert InvalidLeverageBands();
        }
        if (cfg.profitSkimBps == 0) revert InvalidParams();
        if (cfg.profitSkimBps > 10_000) revert InvalidParams();
        if (cfg.maxBasisBps > MAX_BASIS_BPS) revert InvalidParams();
        if (cfg.maxOrderPremiumBps > MAX_PREMIUM_BPS) revert InvalidParams();
        if (cfg.sweepBountyBps > MAX_SWEEP_BOUNTY_BPS) revert InvalidParams();
        if (cfg.minOrderNotionalUsd6 == 0) revert InvalidParams();
        if (cfg.minSkimUsd6 == 0) revert InvalidParams();
    }
}
