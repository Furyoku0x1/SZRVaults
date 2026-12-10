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
import { BaseAccumulationStrategy, IStrategyToken } from "./BaseAccumulationStrategy.sol";

/// @notice Chain-agnostic Model C yield-funded principal-safe perpetual ratchet strategy.
/// @dev Harvested `IndexPool` yield funds an isolated perpetual position through any
/// `IPerpExecutionLane` adapter (HyperCore `CoreWriterPerpLane` on Elysium, or EVM perpetual
/// venue adapters on Robinhood Chain, Arbitrum, Base, etc.) governed across four regimes:
/// margin defense on dips, basis-guarded scale-in, emergency deleverage, and automatic profit
/// skimming on rallies. Skimmed profits stream to `IndexYieldVault` depositors as either
/// `fundingToken` (e.g. USDC/USDG) or an oracle-bounded spot asset (Ratchet-to-Spot).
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
        IPriceOracle oracle;
        uint16 maxSlippageBps;
        address curator;
        IPerpExecutionLane lane;
        address fundingToken;
        address rewardToken;
        address spotSwapPool;
        uint32 perpAsset;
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
    }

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

    uint32 public immutable perpAsset;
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
    uint16 public sweepBountyBps;
    uint64 public actionCooldown;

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
    error AmountOverflow();
    error CooldownActive();
    error NoActionNeeded();
    error NothingToSweep();
    error ZeroPrice();

    event CuratorNominated(address indexed next);
    event CuratorSet(address indexed next);
    event ActionCooldownSet(uint64 cooldown);
    event SweepBountyLowered(uint16 bountyBps);
    event HarvestFundedPerp(uint256 fundingAmount, uint64 usd6);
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
        spotSwapPoolId = _poolId(cfg.spotSwapPool);
        perpAsset = cfg.perpAsset;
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

    /// @notice Curator recovery for margin stranded in an intermediate spot/escrow balance on the
    /// execution lane after a failed async step.
    function recoverSpot(uint64 usd6, bool toPerp) external nonReentrant onlyCurator {
        if (toPerp) lastDepositTime = uint64(block.timestamp);
        lane.moveSpot(usd6, toPerp);
    }

    /// @notice Called by `IndexYieldVault.harvest()`. Converts harvested shares into
    /// `fundingToken`, deposits isolated margin into `lane`, and executes the planned action.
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
        emit HarvestFundedPerp(fundingAmount, usd6);

        Plan memory plan;
        if (!_coolingDown()) plan = planAction(usd6);
        depositedUsd6 += usd6;
        if (plan.kind != ActionKind.NONE) {
            if (plan.kind != ActionKind.MARGIN_ONLY) _executePlan(plan);
        }
        return 0;
    }

    /// @notice Permissionless rebalance tick handling profit skims, emergency deleverage, or
    /// delayed scale-in once basis normalizes. Protected by `actionCooldown`.
    function rebalance() external nonReentrant returns (ActionKind executed) {
        if (_coolingDown()) revert CooldownActive();
        _forgetLiquidatedMargin();
        Plan memory plan = planAction(0);
        if (plan.kind == ActionKind.NONE) revert NoActionNeeded();
        if (plan.kind == ActionKind.MARGIN_ONLY) revert NoActionNeeded();
        if (!_executePlan(plan)) revert NoActionNeeded();
        return plan.kind;
    }

    /// @notice Async order fill callback from `lane`. Clears `pendingIntentId` and lifts the
    /// cooldown early once the venue confirms a terminal status.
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
    }

    function _coolingDown() internal view returns (bool) {
        if (lastActionTime == 0) return false;
        return block.timestamp < uint256(lastActionTime) + uint256(actionCooldown);
    }

    function _forgetLiquidatedMargin() internal {
        if (block.timestamp < uint256(lastDepositTime) + uint256(actionCooldown)) return;
        IPerpExecutionLane.MarginState memory margin = lane.marginState();
        if (margin.ntlPosUsd6 != 0) return;
        uint256 equity =
            margin.accountValueUsd6 > 0 ? uint256(int256(margin.accountValueUsd6)) : 0;
        if (equity < depositedUsd6) depositedUsd6 = equity;
    }

    /// @notice Sweeps withdrawn profits into `IndexYieldVault` (converting to `rewardToken` under
    /// oracle slippage bounds in Ratchet-to-Spot mode) and triggers reward streaming.
    function sweepProfits() external returns (uint256 rewardSent, uint256 keeperPaid) {
        return sweepProfits(0);
    }

    /// @notice As `sweepProfits()`, capped at `maxAmount` of `fundingToken` (`0` = everything).
    function sweepProfits(uint256 maxAmount)
        public
        nonReentrant
        returns (uint256 rewardSent, uint256 keeperPaid)
    {
        lane.claimWithdrawn(fundingToken, address(this));
        uint256 available = fundingToken.balanceOf(address(this));
        if (maxAmount != 0) {
            if (maxAmount < available) {
                if (_toUsd6(maxAmount) < minSkimUsd6) revert InvalidParams();
                available = maxAmount;
            }
        }
        if (available == 0) revert NothingToSweep();

        uint256 outAmount = available;
        if (rewardToken != fundingToken) {
            uint256 usdVal = oracle.valueUsd(fundingToken, available);
            outAmount = _swapExactIn(spotSwapPoolId, fundingToken, rewardToken, available);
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

    /// @notice Evaluates the 4-regime leverage-band state machine from `lane.marginState()`.
    function planAction(uint256 newMarginUsd6) public view returns (Plan memory plan) {
        IPerpExecutionLane.MarginState memory margin = lane.marginState();
        if (newMarginUsd6 > type(uint64).max) revert AmountOverflow();
        int256 signedEquity = int256(margin.accountValueUsd6);
        int256 signedTotal = signedEquity + int256(newMarginUsd6);
        uint256 equity = signedEquity > 0 ? uint256(signedEquity) : 0;
        uint256 totalEquity = signedTotal > 0 ? uint256(signedTotal) : 0;
        uint256 ntl = uint256(margin.ntlPosUsd6);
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
            if (equity < depositedUsd6 + minSkimUsd6) {
                return _planScaleIn(totalEquity, ntl, newMarginUsd6, effLevBps);
            }
            // A profit too small to skim must not block the scale-in below.
            Plan memory skimPlan = _planProfitRatchet(
                equity, ntl, margin.withdrawableUsd6, effLevBps, equity - depositedUsd6
            );
            if (skimPlan.kind != ActionKind.NONE) return skimPlan;
        }
        return _planScaleIn(totalEquity, ntl, newMarginUsd6, effLevBps);
    }

    /// @notice Live perpetual position reported by `lane`.
    function livePosition() external view returns (IPerpExecutionLane.PerpPosition memory) {
        return lane.livePosition(perpAsset);
    }

    /// @notice Returns true if venue `markPxWad` has diverged adversely from `oraclePxWad` past
    /// `maxBasisBps`.
    function isBasisOverheated() public view returns (bool) {
        IPerpExecutionLane.PerpPrices memory px = lane.prices(perpAsset);
        if (px.markPxWad == 0) revert ZeroPrice();
        if (px.oraclePxWad == 0) revert ZeroPrice();
        if (isLong) {
            if (px.markPxWad <= px.oraclePxWad) return false;
            return (px.markPxWad - px.oraclePxWad) * 10_000 > px.oraclePxWad * maxBasisBps;
        }
        if (px.oraclePxWad <= px.markPxWad) return false;
        return (px.oraclePxWad - px.markPxWad) * 10_000 > px.oraclePxWad * maxBasisBps;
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
        if (skim > profit) skim = profit;
        if (skim < minSkimUsd6) return plan;
        if (skim > type(uint64).max) revert AmountOverflow();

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
        (uint64 limitPx, uint64 sz) =
            lane.quoteOrder(perpAsset, plan.orderNotionalUsd6, isBuy, maxOrderPremiumBps);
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
                cloid: cloid
            })
        );
        pendingIntentId = intentId;
        emit PerpActionExecuted(plan.kind, intentId, cloid, sz, limitPx);
        return true;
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
