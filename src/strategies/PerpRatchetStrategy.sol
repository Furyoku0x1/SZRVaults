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
        uint8 perpSzDecimals;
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
    /// CoreWriter orders settle on HyperCore a few seconds after the EVM block, so two actions
    /// closer together than this would both act on the same stale precompile state.
    uint64 public constant MIN_ACTION_COOLDOWN = 5;
    uint64 public constant MAX_ACTION_COOLDOWN = 1 hours;
    uint8 internal constant PERP_MAX_DECIMALS = 6;
    uint256 internal constant CORE_PRICE_SCALE = 1e8;
    uint256 internal constant CORE_SZ_SCALE = 1e8;

    IPerpExecutionLane public immutable lane;
    address public immutable fundingToken;
    uint8 public immutable fundingDecimals;
    address public immutable rewardToken;
    address public immutable spotSwapPool;

    uint32 public immutable perpAsset;
    uint8 public immutable perpPriceDecimals;
    uint8 public immutable perpSzDecimals;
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
    /// Total margin (1e6 USD) ever deposited from harvests. Equity above this is profit; equity
    /// at or below it is deposited margin and is never skimmed.
    uint256 public depositedUsd6;
    uint64 public lastDepositTime;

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
        perpSzDecimals = cfg.perpSzDecimals;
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

    /// @notice Curator recovery for USDC left in the lane's HyperCore spot balance when an
    /// async step failed (for example a class transfer sent before the account existed).
    function recoverSpot(uint64 usd6, bool toPerp) external nonReentrant onlyCurator {
        // Recovered margin is in flight again; do not mistake the gap for a liquidation.
        if (toPerp) lastDepositTime = uint64(block.timestamp);
        lane.moveSpot(usd6, toPerp);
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
        (address[] memory tokens, uint256[] memory received) = _exitIndexPool(yieldShares);
        (uint256 fundingAmount, uint256 swappedOut, uint256 swappedUsd) =
            _swapBasketOnPool(indexPool, tokens, received, fundingToken);
        if (fundingAmount == 0) revert NothingConverted();
        _enforceSwapFloor(swappedUsd, fundingToken, swappedOut);

        uint64 usd6 = _toUsd6(fundingAmount);
        // Before the deposit, so a lane that credits margin at once is not counted twice.
        _forgetLiquidatedMargin();
        fundingToken.safeApproveWithRetry(address(lane), fundingAmount);
        lane.depositMargin(fundingToken, fundingAmount, usd6);
        fundingToken.safeApprove(address(lane), 0);
        lastDepositTime = uint64(block.timestamp);
        emit HarvestFundedPerp(yieldShares, fundingAmount, usd6);

        // An action sent moments ago has not settled on HyperCore yet, so planning now would
        // read stale state and stack a second order. The margin is deposited either way;
        // `rebalance()` picks it up once the cooldown has passed.
        // `planAction` expects `depositedUsd6` without the margin it is told about, so the
        // deposit is booked only after planning.
        Plan memory plan;
        if (!_coolingDown()) plan = planAction(usd6);
        depositedUsd6 += usd6;
        if (plan.kind != ActionKind.NONE) {
            if (plan.kind != ActionKind.MARGIN_ONLY) _executePlan(plan);
        }
        return 0;
    }

    /// @notice Permissionless rebalance tick handling profit skims, emergency deleverage, or
    /// delayed scale-in once basis normalizes. Protected by `actionCooldown` for 100 ms blocks.
    function rebalance() external nonReentrant returns (ActionKind executed) {
        if (_coolingDown()) revert CooldownActive();
        // Otherwise a reopen after a liquidation would hide the loss behind a live position.
        _forgetLiquidatedMargin();
        Plan memory plan = planAction(0);
        if (plan.kind == ActionKind.NONE) revert NoActionNeeded();
        if (plan.kind == ActionKind.MARGIN_ONLY) revert NoActionNeeded();
        if (!_executePlan(plan)) revert NoActionNeeded();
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
        emit OrderReceiptRecorded(intentId, cloid, status, filledSz, avgPx);
        // A zero id never names a real order; without this any receipt would lift the cooldown.
        if (intentId == bytes32(0)) return;
        if (intentId != pendingIntentId) return;
        pendingIntentId = bytes32(0);
        lastActionTime = 0;
    }

    function _coolingDown() internal view returns (bool) {
        if (lastActionTime == 0) return false;
        return block.timestamp < uint256(lastActionTime) + uint256(actionCooldown);
    }

    /// @dev Margin lost to a liquidation never comes back, so it must stop counting as
    /// principal or the profit ratchet would stay off forever. Only applies once the account
    /// is flat and the previous deposit has had time to land on HyperCore.
    function _forgetLiquidatedMargin() internal {
        if (block.timestamp < uint256(lastDepositTime) + uint256(actionCooldown)) return;
        address account = lane.perpAccount();
        HyperCorePrecompiles.AccountMarginSummary memory margin =
            HyperCorePrecompiles.accountMarginSummary(marginSummaryTarget, account);
        if (margin.ntlPos != 0) return;
        uint256 equity = margin.accountValue > 0 ? uint256(int256(margin.accountValue)) : 0;
        if (equity < depositedUsd6) depositedUsd6 = equity;
    }

    /// @notice Sweeps bridged-back USDC profits into `IndexYieldVault` (converting to `rewardToken`
    /// with HyperCore oracle bounds in Ratchet-to-Spot mode) and triggers reward streaming.
    function sweepProfits() external returns (uint256 rewardSent, uint256 keeperPaid) {
        return sweepProfits(0);
    }

    /// @notice As `sweepProfits()`, capped at `maxAmount` of `fundingToken` (0 = everything)
    /// so a balance larger than the swap pool's depth or outflow limit can go in pieces.
    function sweepProfits(uint256 maxAmount)
        public
        nonReentrant
        returns (uint256 rewardSent, uint256 keeperPaid)
    {
        // Withdrawn margin bridges back to the lane's EVM address; pull it in first.
        lane.claimWithdrawn(fundingToken, address(this));
        uint256 available = fundingToken.balanceOf(address(this));
        if (maxAmount != 0) {
            if (maxAmount < available) {
                // A capped sweep must be a real chunk: slivers round the swap output and the
                // vault fee down to nothing.
                if (_toUsd6(maxAmount) < minSkimUsd6) revert InvalidParams();
                available = maxAmount;
            }
        }
        if (available == 0) revert NothingToSweep();

        uint256 outAmount = available;
        if (rewardToken != fundingToken) {
            uint256 usdVal = oracle.valueUsd(fundingToken, available);
            outAmount = _swapExactIn(spotSwapPool, fundingToken, rewardToken, available);
            _enforceOracleFloor(usdVal, rewardToken, outAmount);
        }
        if (outAmount == 0) revert NothingConverted();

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
        if (newMarginUsd6 > type(uint64).max) revert AmountOverflow();
        int256 signedEquity = int256(margin.accountValue);
        int256 signedTotal = signedEquity + int256(newMarginUsd6);
        uint256 equity = signedEquity > 0 ? uint256(signedEquity) : 0;
        uint256 totalEquity = signedTotal > 0 ? uint256(signedTotal) : 0;
        uint256 ntl = uint256(margin.ntlPos);
        // An open position with no equity is infinitely levered, not unlevered.
        uint256 effLevBps;
        if (equity != 0) effLevBps = ntl.fullMulDiv(10_000, equity);
        else if (ntl != 0) effLevBps = type(uint256).max;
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
            // Low leverage with no profit is undeployed margin (a partial fill or a deposit
            // made during margin defense), which should be put to work, not skimmed.
            // Neither side includes `newMarginUsd6`, so a deposit still in flight does not
            // distort the profit. Profit too small to skim should not hold leverage down.
            if (equity < depositedUsd6 + minSkimUsd6) {
                return _planScaleIn(totalEquity, ntl, newMarginUsd6, effLevBps);
            }
            uint64 free = HyperCorePrecompiles.withdrawable(withdrawableTarget, account);
            return _planProfitRatchet(equity, ntl, free, effLevBps, equity - depositedUsd6);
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
        uint256 effLevBps,
        uint256 profit
    ) internal view returns (Plan memory plan) {
        plan.effLevBps = effLevBps;
        uint256 neededEquity = ntl.fullMulDiv(10_000, targetLeverageBps);
        if (equity <= neededEquity) return plan;
        uint256 excess = equity - neededEquity;
        uint256 skim = excess * profitSkimBps / 10_000;
        // Never skim more than the profit not yet withdrawn.
        if (skim > profit) skim = profit;
        if (skim < minSkimUsd6) return plan;
        if (skim > type(uint64).max) revert AmountOverflow();

        // Withdraw whatever is free first. Trimming lowers the equity the position needs and
        // so raises the skim target; sizing a trim to the full shortfall never converges and
        // ends up closing the position. Trim only to free one minimum skim.
        if (uint256(freeWithdrawable) >= minSkimUsd6) {
            if (skim > uint256(freeWithdrawable)) skim = uint256(freeWithdrawable);
            plan.kind = ActionKind.PROFIT_WITHDRAW;
            plan.withdrawUsd6 = uint64(skim);
            return plan;
        }
        uint256 shortfall = uint256(minSkimUsd6) - uint256(freeWithdrawable);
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

    /// @dev Returns false, without starting the cooldown, when nothing could be sent.
    function _executePlan(Plan memory plan) internal returns (bool sent) {
        if (plan.kind == ActionKind.PROFIT_WITHDRAW) {
            lastActionTime = uint64(block.timestamp);
            pendingIntentId = bytes32(0);
            lane.withdrawMargin(plan.withdrawUsd6, address(this));
            emit PerpActionExecuted(plan.kind, bytes32(0), 0, plan.withdrawUsd6, 0);
            return true;
        }
        bool reduceOnly = plan.kind != ActionKind.OPEN_OR_SCALE_IN;
        bool isBuy = reduceOnly ? !isLong : isLong;
        (uint64 limitPx, uint64 sz) = _quoteOrder(plan.orderNotionalUsd6, isBuy);
        if (sz == 0) return false;
        if (limitPx == 0) return false;
        lastActionTime = uint64(block.timestamp);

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
        return true;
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
        // HyperCore silently drops orders that break its tick and lot rules. Buys round the
        // price down and sells round it up, so the premium cap is never exceeded.
        rawLim = CoreWriterLib.quantizePx(rawLim, perpSzDecimals, PERP_MAX_DECIMALS, !isBuy);
        rawSz = CoreWriterLib.quantizeSz(rawSz, perpSzDecimals);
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
        if (cfg.perpSzDecimals > PERP_MAX_DECIMALS) revert InvalidParams();
        // HyperCore scales perp prices by 10^(6 - szDecimals); the two must agree or every
        // order is mispriced.
        if (cfg.perpPriceDecimals + cfg.perpSzDecimals != PERP_MAX_DECIMALS) {
            revert InvalidParams();
        }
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
