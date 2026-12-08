// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { CoreWriterLib } from "../elysium/CoreWriterLib.sol";
import { HyperCorePrecompiles } from "../elysium/HyperCorePrecompiles.sol";
import { IHyperCoreOracle } from "../interfaces/IHyperCoreOracle.sol";
import { IIndexYieldVault } from "../interfaces/IIndexYieldVault.sol";
import {
    IPerpExecutionCallback,
    IPerpExecutionLane
} from "../interfaces/IPerpExecutionLane.sol";
import { BaseAccumulationStrategy, IStrategyToken } from "./BaseAccumulationStrategy.sol";

/// @notice Model C yield-funded principal-safe perpetual ratchet strategy.
/// @dev Harvested `IndexPool` yield funds a leveraged HyperCore perp position governed by live
/// read precompiles (`0x0800`, `0x0803`, `0x0806`, `0x0807`, `0x080f`) across four regimes:
/// margin defense on dips, basis-guarded scale-in, emergency deleverage, and automatic profit
/// skimming on rallies. Skimmed profits bridge back to EVM and stream to `IndexYieldVault`
/// depositors as either `USDC` or an oracle-bounded spot asset (Ratchet-to-Spot).
contract PerpRatchetStrategy is BaseAccumulationStrategy, IPerpExecutionCallback {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    enum ActionKind {
        NONE,
        MARGIN_ONLY,
        OPEN_OR_SCALE_IN,
        PROFIT_TRIM,
        PROFIT_WITHDRAW,
        DELEVERAGE
    }

    struct Plan {
        ActionKind kind;
        uint256 orderNotionalUsd6;
        uint64 withdrawUsd6;
        uint256 effLevBps;
    }

    struct RatchetConfig {
        address indexPool;
        IHyperCoreOracle oracle;
        uint16 maxSlippageBps;
        address curator;
        IPerpExecutionLane lane;
        address fundingToken;
        address rewardToken;
        address spotSwapPool;
        uint32 perpAsset;
        uint8 perpPriceDecimals;
        bool isLong;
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
        address positionTarget;
        address withdrawableTarget;
        address marginSummaryTarget;
        address markPxTarget;
        address oraclePxTarget;
    }

    uint32 public constant MIN_ALLOWED_LEV_BPS = 10_000;
    uint32 public constant MAX_ALLOWED_LEV_BPS = 200_000;
    uint16 public constant MAX_PREMIUM_BPS = 1_000;
    uint16 public constant MAX_BASIS_BPS = 2_000;
    uint16 public constant MAX_SWEEP_BOUNTY_BPS = 500;
    uint256 internal constant CORE_PRICE_SCALE = 1e8;
    uint256 internal constant CORE_SZ_SCALE = 1e8;

    IPerpExecutionLane public immutable lane;
    address public immutable fundingToken;
    uint8 public immutable fundingDecimals;
    address public immutable rewardToken;
    address public immutable spotSwapPool;

    uint32 public immutable perpAsset;
    uint8 public immutable perpPriceDecimals;
    bool public immutable isLong;
    uint32 public immutable minLeverageBps;
    uint32 public immutable targetLeverageBps;
    uint32 public immutable maxLeverageBps;
    uint32 public immutable emergencyLeverageBps;
    uint16 public immutable profitSkimBps;
    uint16 public immutable maxBasisBps;
    uint16 public immutable maxOrderPremiumBps;
    uint64 public immutable minOrderNotionalUsd6;
    uint64 public immutable minSkimUsd6;

    address public curator;
    address public nominee;
    bool public nativeLocked;
    uint16 public sweepBountyBps;
    uint64 public actionCooldown;

    address public positionTarget;
    address public withdrawableTarget;
    address public marginSummaryTarget;
    address public markPxTarget;
    address public oraclePxTarget;

    uint64 public lastActionTime;
    uint128 public nextCloid;
    bytes32 public pendingIntentId;

    error NotCurator();
    error NotLane();
    error InvalidLeverageBands();
    error InvalidParams();
    error AlreadyNative();
    error AmountOverflow();
    error CooldownActive();
    error NoActionNeeded();
    error NothingToSweep();
    error ZeroPrice();

    event CuratorNominated(address indexed next);
    event CuratorSet(address indexed next);
    event SwitchedToNative();
    event ActionCooldownSet(uint64 cooldown);
    event SweepBountyLowered(uint16 bountyBps);
    event HarvestFundedPerp(uint256 yieldShares, uint256 fundingAmount, uint64 usd6);
    event PerpActionExecuted(
        ActionKind indexed kind, bytes32 intentId, uint128 cloid, uint64 amountOrSize, uint64 px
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

    constructor(RatchetConfig memory cfg)
        BaseAccumulationStrategy(cfg.indexPool, cfg.oracle, cfg.maxSlippageBps)
    {
        _validateConfig(cfg);
        lane = cfg.lane;
        fundingToken = cfg.fundingToken;
        fundingDecimals = IStrategyToken(cfg.fundingToken).decimals();
        rewardToken = cfg.rewardToken;
        spotSwapPool = cfg.spotSwapPool;
        perpAsset = cfg.perpAsset;
        perpPriceDecimals = cfg.perpPriceDecimals;
        isLong = cfg.isLong;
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

        positionTarget = cfg.positionTarget == address(0)
            ? HyperCorePrecompiles.POSITION
            : cfg.positionTarget;
        withdrawableTarget = cfg.withdrawableTarget == address(0)
            ? HyperCorePrecompiles.WITHDRAWABLE
            : cfg.withdrawableTarget;
        marginSummaryTarget = cfg.marginSummaryTarget == address(0)
            ? HyperCorePrecompiles.ACCOUNT_MARGIN_SUMMARY
            : cfg.marginSummaryTarget;
        markPxTarget =
            cfg.markPxTarget == address(0) ? HyperCorePrecompiles.MARK_PX : cfg.markPxTarget;
        oraclePxTarget = cfg.oraclePxTarget == address(0)
            ? HyperCorePrecompiles.ORACLE_PX
            : cfg.oraclePxTarget;
    }

    modifier onlyCurator() {
        if (msg.sender != curator) revert NotCurator();
        _;
    }

    function outputToken() external view returns (address) {
        return rewardToken;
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
        actionCooldown = nextCooldown;
        emit ActionCooldownSet(nextCooldown);
    }

    function lowerSweepBounty(uint16 nextBountyBps) external onlyCurator {
        if (nextBountyBps > sweepBountyBps) revert InvalidParams();
        sweepBountyBps = nextBountyBps;
        emit SweepBountyLowered(nextBountyBps);
    }

    /// @notice One-way switch locking all HyperCore read precompiles to canonical addresses.
    function switchToNative() external onlyCurator {
        if (nativeLocked) revert AlreadyNative();
        nativeLocked = true;
        positionTarget = HyperCorePrecompiles.POSITION;
        withdrawableTarget = HyperCorePrecompiles.WITHDRAWABLE;
        marginSummaryTarget = HyperCorePrecompiles.ACCOUNT_MARGIN_SUMMARY;
        markPxTarget = HyperCorePrecompiles.MARK_PX;
        oraclePxTarget = HyperCorePrecompiles.ORACLE_PX;
        emit SwitchedToNative();
    }

    /// @notice Called by `IndexYieldVault.harvest()`. Converts harvested shares into USDC,
    /// deposits margin into HyperCore, and executes the planned leverage-band action.
    function executeHarvest(uint256 yieldShares, bytes calldata)
        external
        nonReentrant
        onlyVault
        returns (uint256)
    {
        if (yieldShares == 0) revert ZeroAmount();
        (address[] memory tokens,) = _exitIndexPool(yieldShares);
        (uint256 fundingAmount, uint256 convertedUsd) =
            _swapBasketOnPool(indexPool, tokens, fundingToken);
        _enforceOracleFloor(convertedUsd, fundingToken, fundingAmount);

        uint64 usd6 = _toUsd6(fundingAmount);
        fundingToken.safeApproveWithRetry(address(lane), fundingAmount);
        lane.depositMargin(fundingToken, fundingAmount, usd6);
        fundingToken.safeApprove(address(lane), 0);
        emit HarvestFundedPerp(yieldShares, fundingAmount, usd6);

        Plan memory plan = planAction(usd6);
        if (plan.kind != ActionKind.NONE) {
            if (plan.kind != ActionKind.MARGIN_ONLY) _executePlan(plan);
        }
        return 0;
    }

    /// @notice Permissionless rebalance tick handling profit skims, emergency deleverage, or
    /// delayed scale-in once basis normalizes. Protected by `actionCooldown` for 100 ms blocks.
    function rebalance() external nonReentrant returns (ActionKind executed) {
        if (block.timestamp < uint256(lastActionTime) + uint256(actionCooldown)) {
            revert CooldownActive();
        }
        Plan memory plan = planAction(0);
        if (plan.kind == ActionKind.NONE) revert NoActionNeeded();
        if (plan.kind == ActionKind.MARGIN_ONLY) revert NoActionNeeded();
        _executePlan(plan);
        return plan.kind;
    }

    /// @notice Async order fill callback for `ElysiumCoreWriter` / Asyncium lanes. Clears
    /// `pendingIntentId` and lifts the cooldown early once HyperCore confirms a terminal status.
    function onOrderReceipt(
        bytes32 intentId,
        uint128 cloid,
        ReceiptStatus status,
        uint64 filledSz,
        uint64 avgPx
    ) external {
        if (msg.sender != address(lane)) revert NotLane();
        if (intentId == pendingIntentId) {
            pendingIntentId = bytes32(0);
            lastActionTime = 0;
        }
        emit OrderReceiptRecorded(intentId, cloid, status, filledSz, avgPx);
    }

    /// @notice Sweeps bridged-back USDC profits into `IndexYieldVault` (converting to `rewardToken`
    /// with HyperCore oracle bounds in Ratchet-to-Spot mode) and triggers reward streaming.
    function sweepProfits()
        external
        nonReentrant
        returns (uint256 rewardSent, uint256 keeperPaid)
    {
        uint256 available = fundingToken.balanceOf(address(this));
        if (available == 0) revert NothingToSweep();

        uint256 outAmount = available;
        if (rewardToken != fundingToken) {
            uint256 usdVal = oracle.valueUsd(fundingToken, available);
            outAmount = _swapExactIn(spotSwapPool, fundingToken, rewardToken, available);
            _enforceOracleFloor(usdVal, rewardToken, outAmount);
        }

        keeperPaid = outAmount * sweepBountyBps / 10_000;
        if (keeperPaid != 0) rewardToken.safeTransfer(msg.sender, keeperPaid);

        rewardSent = outAmount - keeperPaid;
        rewardToken.safeTransfer(vault, rewardSent);
        IIndexYieldVault(vault).syncRewards();
        emit ProfitsSwept(msg.sender, available, rewardSent, keeperPaid);
    }

    /// @notice Evaluates the 4-regime leverage-band state machine from live HyperCore precompiles.
    function planAction(uint256 newMarginUsd6) public view returns (Plan memory plan) {
        address account = lane.perpAccount();
        HyperCorePrecompiles.AccountMarginSummary memory margin =
            HyperCorePrecompiles.accountMarginSummary(marginSummaryTarget, account);
        uint256 equity = margin.accountValue > 0 ? uint256(int256(margin.accountValue)) : 0;
        uint256 ntl = uint256(margin.ntlPos);
        uint256 totalEquity = equity + newMarginUsd6;
        uint256 effLevBps = equity != 0 ? ntl.fullMulDiv(10_000, equity) : 0;
        plan.effLevBps = effLevBps;

        if (ntl == 0) return _planFlat(totalEquity, newMarginUsd6);
        if (emergencyLeverageBps != 0) {
            if (effLevBps > emergencyLeverageBps) {
                return _planDeleverage(totalEquity, ntl, effLevBps);
            }
        }
        if (effLevBps >= maxLeverageBps) {
            plan.kind = newMarginUsd6 != 0 ? ActionKind.MARGIN_ONLY : ActionKind.NONE;
            return plan;
        }
        if (effLevBps < minLeverageBps) {
            uint64 free = HyperCorePrecompiles.withdrawable(withdrawableTarget, account);
            return _planProfitRatchet(equity, ntl, free, effLevBps);
        }
        return _planScaleIn(totalEquity, ntl, newMarginUsd6, effLevBps);
    }

    /// @notice Live HyperCore perpetual position for the strategy's perp account.
    function livePosition() external view returns (HyperCorePrecompiles.Position memory) {
        return
            HyperCorePrecompiles.position(positionTarget, lane.perpAccount(), uint16(perpAsset));
    }

    /// @notice Returns true if perp `markPx` has diverged adversely from `oraclePx` past
    /// `maxBasisBps`.
    function isBasisOverheated() public view returns (bool) {
        uint256 mark = HyperCorePrecompiles.markPx(markPxTarget, perpAsset);
        uint256 orac = HyperCorePrecompiles.oraclePx(oraclePxTarget, perpAsset);
        if (mark == 0) revert ZeroPrice();
        if (orac == 0) revert ZeroPrice();
        if (isLong) {
            if (mark <= orac) return false;
            return (mark - orac) * 10_000 > orac * maxBasisBps;
        }
        if (orac <= mark) return false;
        return (orac - mark) * 10_000 > orac * maxBasisBps;
    }

    function _planFlat(uint256 totalEquity, uint256 newMarginUsd6)
        internal
        view
        returns (Plan memory plan)
    {
        if (totalEquity == 0) return plan;
        if (isBasisOverheated()) {
            plan.kind = newMarginUsd6 != 0 ? ActionKind.MARGIN_ONLY : ActionKind.NONE;
            return plan;
        }
        uint256 desiredNtl = totalEquity.fullMulDiv(targetLeverageBps, 10_000);
        if (desiredNtl < minOrderNotionalUsd6) {
            plan.kind = newMarginUsd6 != 0 ? ActionKind.MARGIN_ONLY : ActionKind.NONE;
            return plan;
        }
        plan.kind = ActionKind.OPEN_OR_SCALE_IN;
        plan.orderNotionalUsd6 = desiredNtl;
    }

    function _planDeleverage(uint256 totalEquity, uint256 ntl, uint256 effLevBps)
        internal
        view
        returns (Plan memory plan)
    {
        plan.effLevBps = effLevBps;
        uint256 targetNtl = totalEquity.fullMulDiv(targetLeverageBps, 10_000);
        if (ntl <= targetNtl) {
            plan.kind = ActionKind.NONE;
            return plan;
        }
        uint256 trimNtl = ntl - targetNtl;
        if (trimNtl < minOrderNotionalUsd6) {
            trimNtl = ntl < minOrderNotionalUsd6 ? ntl : minOrderNotionalUsd6;
        }
        plan.kind = ActionKind.DELEVERAGE;
        plan.orderNotionalUsd6 = trimNtl;
    }

    function _planProfitRatchet(
        uint256 equity,
        uint256 ntl,
        uint64 freeWithdrawable,
        uint256 effLevBps
    ) internal view returns (Plan memory plan) {
        plan.effLevBps = effLevBps;
        uint256 neededEquity = ntl.fullMulDiv(10_000, targetLeverageBps);
        if (equity <= neededEquity) return plan;
        uint256 excess = equity - neededEquity;
        uint256 skim = excess * profitSkimBps / 10_000;
        if (skim < minSkimUsd6) return plan;
        if (skim > type(uint64).max) revert AmountOverflow();

        if (uint256(freeWithdrawable) >= skim) {
            plan.kind = ActionKind.PROFIT_WITHDRAW;
            plan.withdrawUsd6 = uint64(skim);
            return plan;
        }
        uint256 shortfall = skim - uint256(freeWithdrawable);
        uint256 trimNtl = shortfall.fullMulDiv(targetLeverageBps, 10_000);
        if (trimNtl < minOrderNotionalUsd6) trimNtl = minOrderNotionalUsd6;
        if (trimNtl > ntl) trimNtl = ntl;
        plan.kind = ActionKind.PROFIT_TRIM;
        plan.orderNotionalUsd6 = trimNtl;
    }

    function _planScaleIn(
        uint256 totalEquity,
        uint256 ntl,
        uint256 newMarginUsd6,
        uint256 effLevBps
    ) internal view returns (Plan memory plan) {
        plan.effLevBps = effLevBps;
        if (isBasisOverheated()) {
            plan.kind = newMarginUsd6 != 0 ? ActionKind.MARGIN_ONLY : ActionKind.NONE;
            return plan;
        }
        uint256 desiredNtl = totalEquity.fullMulDiv(targetLeverageBps, 10_000);
        if (desiredNtl <= ntl) {
            plan.kind = newMarginUsd6 != 0 ? ActionKind.MARGIN_ONLY : ActionKind.NONE;
            return plan;
        }
        uint256 addNtl = desiredNtl - ntl;
        if (addNtl < minOrderNotionalUsd6) {
            plan.kind = newMarginUsd6 != 0 ? ActionKind.MARGIN_ONLY : ActionKind.NONE;
            return plan;
        }
        plan.kind = ActionKind.OPEN_OR_SCALE_IN;
        plan.orderNotionalUsd6 = addNtl;
    }

    function _executePlan(Plan memory plan) internal {
        lastActionTime = uint64(block.timestamp);
        if (plan.kind == ActionKind.PROFIT_WITHDRAW) {
            lane.withdrawMargin(plan.withdrawUsd6, address(this));
            emit PerpActionExecuted(plan.kind, bytes32(0), 0, plan.withdrawUsd6, 0);
            return;
        }
        bool reduceOnly = plan.kind != ActionKind.OPEN_OR_SCALE_IN;
        bool isBuy = reduceOnly ? !isLong : isLong;
        (uint64 limitPx, uint64 sz) = _quoteOrder(plan.orderNotionalUsd6, isBuy);
        if (sz == 0) return;

        uint128 cloid = ++nextCloid;
        bytes32 intentId = lane.submitOrder(
            IPerpExecutionLane.PerpOrder({
                asset: perpAsset,
                isBuy: isBuy,
                limitPx: limitPx,
                sz: sz,
                reduceOnly: reduceOnly,
                tif: CoreWriterLib.TIF_IOC,
                cloid: cloid
            })
        );
        pendingIntentId = intentId;
        emit PerpActionExecuted(plan.kind, intentId, cloid, sz, limitPx);
    }

    function _quoteOrder(uint256 notionalUsd6, bool isBuy)
        internal
        view
        returns (uint64 limitPx, uint64 sz)
    {
        uint256 rawMark = HyperCorePrecompiles.markPx(markPxTarget, perpAsset);
        if (rawMark == 0) revert ZeroPrice();
        uint256 markWad = rawMark * (10 ** (18 - perpPriceDecimals));
        uint256 limWad = isBuy
            ? markWad * (10_000 + maxOrderPremiumBps) / 10_000
            : markWad * (10_000 - maxOrderPremiumBps) / 10_000;
        uint256 rawLim = limWad.fullMulDiv(CORE_PRICE_SCALE, 1e18);
        uint256 notionalWad = notionalUsd6 * 1e12;
        uint256 rawSz = notionalWad.fullMulDiv(CORE_SZ_SCALE, markWad);
        if (rawLim > type(uint64).max) revert AmountOverflow();
        if (rawSz > type(uint64).max) revert AmountOverflow();
        limitPx = uint64(rawLim);
        sz = uint64(rawSz);
    }

    function _toUsd6(uint256 amount) internal view returns (uint64) {
        uint256 scaled = fundingDecimals >= 6
            ? amount / (10 ** (fundingDecimals - 6))
            : amount * (10 ** (6 - fundingDecimals));
        if (scaled > type(uint64).max) revert AmountOverflow();
        return uint64(scaled);
    }

    function _validateConfig(RatchetConfig memory cfg) internal pure {
        if (cfg.curator == address(0)) revert ZeroAddress();
        if (address(cfg.lane) == address(0)) revert ZeroAddress();
        if (cfg.fundingToken == address(0)) revert ZeroAddress();
        if (cfg.rewardToken == address(0)) revert ZeroAddress();
        if (cfg.rewardToken != cfg.fundingToken) {
            if (cfg.spotSwapPool == address(0)) revert ZeroAddress();
        }
        if (cfg.perpPriceDecimals > 18) revert InvalidParams();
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
