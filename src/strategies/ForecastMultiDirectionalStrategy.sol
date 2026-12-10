// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IForecastExecutionLane } from "../interfaces/IForecastExecutionLane.sol";
import { IIndexYieldVault } from "../interfaces/IIndexYieldVault.sol";
import { IPriceOracle } from "../interfaces/IPriceOracle.sol";
import { ISwapAdapter } from "../interfaces/ISwapAdapter.sol";
import { BaseAccumulationStrategy } from "./BaseAccumulationStrategy.sol";

/// @notice Multi-asset, **single-instrument** (Long-only, Short-only, Straddle-only, OR
/// Butterfly-only) Forecast Protocol options basket across 2–8 allowlisted markets.
/// @dev Mirrors `MultiAssetDirectionalPerpStrategy`: instrument and market allowlist are
/// permanently immutable. The curator tunes target weights (`<= maxMarketWeightBps`, summing to
/// `10_000`), while permissionless keepers roll per-market weighted tickets, queue/collect
/// `INSIDE`, skim realized payouts, and sweep profits to `IndexYieldVault`.
contract ForecastMultiDirectionalStrategy is BaseAccumulationStrategy {
    using SafeTransferLib for address;

    struct MultiDirectionalConfig {
        address indexPool;
        IPriceOracle oracle;
        uint16 maxSlippageBps;
        address curator;
        IForecastExecutionLane lane;
        IForecastExecutionLane.Instrument instrument;
        IForecastExecutionLane.MarketRef[] markets;
        uint16[] targetWeightsBps;
        uint16 maxMarketWeightBps;
        uint32 lifetime;
        uint64 band;
        address rewardToken;
        address spotSwapPool;
        ISwapAdapter spotSwapAdapter;
        bytes swapRoute;
        uint16 tradeFractionBps;
        uint96 minTradeFeeUsdc;
        uint96 maxTradeFeeUsdc;
        uint16 profitSkimBps;
        uint96 minSkimUsdc;
        uint256 minSalePriceWad;
        uint16 sweepBountyBps;
        uint64 actionCooldown;
    }

    uint256 public constant MIN_MARKETS = 2;
    uint256 public constant MAX_MARKETS = 8;
    uint256 public constant WAD = 1e18;
    /// Lowest `minSalePriceWad` a deployment may choose: an instant `INSIDE` sale can never
    /// give up more than the 20% that `MAX_SLIPPAGE_BPS` allows a swap.
    uint256 public constant MIN_SALE_FLOOR_WAD = 0.9e18;
    uint16 public constant MAX_SWEEP_BOUNTY_BPS = 500;
    uint64 public constant MIN_ACTION_COOLDOWN = 5;
    uint64 public constant MAX_ACTION_COOLDOWN = 7 days;

    IForecastExecutionLane public immutable lane;
    address public immutable usdc;
    address public immutable rewardToken;
    address public immutable spotSwapPool;
    /// `IndexPools` id of `spotSwapPool` (0 when unset).
    uint256 public immutable spotSwapPoolId;
    ISwapAdapter public immutable spotSwapAdapter;

    IForecastExecutionLane.Instrument public immutable instrument;
    uint16 public immutable maxMarketWeightBps;
    uint32 public immutable lifetime;
    uint64 public immutable band;
    uint16 public immutable tradeFractionBps;
    uint96 public immutable minTradeFeeUsdc;
    uint96 public immutable maxTradeFeeUsdc;
    uint16 public immutable profitSkimBps;
    uint96 public immutable minSkimUsdc;
    uint256 public immutable minSalePriceWad;

    IForecastExecutionLane.MarketRef[] internal allowedMarkets;
    uint16[] public weightBps;
    mapping(address kernel => bool) public isAllowedKernel;
    /// Unspent budget per market. Harvests split by weight here, so rolling one market can
    /// only ever spend that market's share.
    mapping(uint256 marketIdx => uint256) public marketBudget;
    mapping(uint256 marketIdx => uint64) public lastMarketRollTime;
    mapping(bytes32 key => bool) internal seenMarketKey;

    address public curator;
    address public nominee;
    uint16 public sweepBountyBps;
    uint64 public actionCooldown;

    error NotCurator();
    error InvalidMarkets();
    error InvalidWeights();
    error InvalidParams();
    error MarketOutOfBounds();
    error KernelNotAllowed();
    error CooldownActive();
    error InsufficientBudget();
    error NothingToQueue();
    error NothingToCollect();
    error NothingToSkim();
    error NothingToSweep();
    error PriceBelowFloor();

    event CuratorNominated(address indexed next);
    event CuratorSet(address indexed next);
    event WeightsUpdated(uint16[] weightsBps);
    event ActionCooldownSet(uint64 cooldown);
    event SweepBountyLowered(uint16 bountyBps);
    event HarvestFundedForecast(uint256 usdcAdded);
    event BudgetReallocated(uint256 indexed fromIdx, uint256 indexed toIdx, uint256 amount);
    event MarketTicketRolled(
        uint256 indexed marketIdx,
        address indexed keeper,
        bytes32 primaryId,
        bytes32 secondaryId,
        uint96 feeUsdc
    );
    event PositionClosed(uint256 indexed marketIdx, bytes32 indexed positionId, uint256 keep);
    event InsideQueued(
        uint256 indexed marketIdx, address indexed keeper, uint256 face, uint256 receiptId
    );
    event ReceiptCollected(
        uint256 indexed marketIdx,
        address indexed keeper,
        uint256 indexed receiptId,
        uint256 amt
    );
    event InsideSaleApproved(
        uint256 indexed marketIdx,
        address indexed buyer,
        uint256 minPriceWad,
        uint256 nonce,
        uint256 deadline,
        bytes32 digest
    );
    event InsideSaleRevoked(uint256 nonce, bytes32 digest);
    event ProfitsSkimmed(
        address indexed kernel,
        address indexed keeper,
        uint256 toVaultUsdc,
        uint256 compoundedUsdc
    );
    event BudgetReturned(address indexed kernel, uint256 amount);
    event ProfitsSwept(
        address indexed keeper, uint256 usdcSwept, uint256 rewardSent, uint256 keeperPaid
    );

    constructor(MultiDirectionalConfig memory cfg)
        BaseAccumulationStrategy(cfg.indexPool, cfg.oracle, cfg.maxSlippageBps)
    {
        _validateConfig(cfg);
        lane = cfg.lane;
        usdc = cfg.lane.usdc();
        rewardToken = cfg.rewardToken;
        spotSwapPool = cfg.spotSwapPool;
        spotSwapPoolId = _poolId(cfg.spotSwapPool);
        spotSwapAdapter = cfg.spotSwapAdapter;
        if (cfg.swapRoute.length != 0) {
            _initSwapRoute(cfg.spotSwapAdapter, usdc, cfg.rewardToken, cfg.swapRoute);
        }
        instrument = cfg.instrument;
        maxMarketWeightBps = cfg.maxMarketWeightBps;
        lifetime = cfg.lifetime;
        band = cfg.band;
        tradeFractionBps = cfg.tradeFractionBps;
        minTradeFeeUsdc = cfg.minTradeFeeUsdc;
        maxTradeFeeUsdc = cfg.maxTradeFeeUsdc;
        profitSkimBps = cfg.profitSkimBps;
        minSkimUsdc = cfg.minSkimUsdc;
        minSalePriceWad = cfg.minSalePriceWad;
        curator = cfg.curator;
        sweepBountyBps = cfg.sweepBountyBps;
        actionCooldown = cfg.actionCooldown;

        _initMarkets(cfg.markets, cfg.targetWeightsBps, cfg.maxMarketWeightBps, cfg.instrument);
    }

    modifier onlyCurator() {
        if (msg.sender != curator) revert NotCurator();
        _;
    }

    function outputToken() external view returns (address) {
        return rewardToken;
    }

    function marketCount() external view returns (uint256) {
        return allowedMarkets.length;
    }

    function marketAt(uint256 idx)
        external
        view
        returns (IForecastExecutionLane.MarketRef memory)
    {
        if (idx >= allowedMarkets.length) revert MarketOutOfBounds();
        return allowedMarkets[idx];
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

    /// @notice Updates target basket weights across the immutable market list (each
    /// `<= maxMarketWeightBps`, summing to `10_000`). Instrument can never change.
    function setTargetWeights(uint16[] calldata nextWeightsBps) external onlyCurator {
        uint256 count = allowedMarkets.length;
        if (nextWeightsBps.length != count) revert InvalidWeights();
        uint256 sum;
        for (uint256 i; i < count; i++) {
            uint16 w = nextWeightsBps[i];
            if (w > maxMarketWeightBps) revert InvalidWeights();
            sum += w;
            weightBps[i] = w;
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

    /// @notice Unspent budget across every market on `kernelAddr`.
    function kernelBudget(address kernelAddr) public view returns (uint256 sum) {
        uint256 count = allowedMarkets.length;
        for (uint256 i; i < count; i++) {
            if (allowedMarkets[i].kernel == kernelAddr) sum += marketBudget[i];
        }
    }

    /// @notice Moves idle USDC budget strictly between two allowlisted markets, moving the cash
    /// as well when they sit on different Forecast kernels.
    function reallocateBudget(uint256 fromIdx, uint256 toIdx, uint256 amount)
        external
        nonReentrant
        onlyCurator
    {
        uint256 count = allowedMarkets.length;
        if (fromIdx >= count) revert MarketOutOfBounds();
        if (toIdx >= count) revert MarketOutOfBounds();
        if (fromIdx == toIdx) revert InvalidParams();
        if (amount == 0) revert ZeroAmount();
        if (amount > marketBudget[fromIdx]) revert InsufficientBudget();

        marketBudget[fromIdx] -= amount;
        address fromKernel = allowedMarkets[fromIdx].kernel;
        address toKernel = allowedMarkets[toIdx].kernel;
        if (fromKernel != toKernel) {
            lane.withdrawCash(fromKernel, amount, address(this));
            usdc.safeApproveWithRetry(address(lane), amount);
            lane.depositCash(toKernel, amount);
            usdc.safeApprove(address(lane), 0);
        }
        marketBudget[toIdx] += amount;
        emit BudgetReallocated(fromIdx, toIdx, amount);
    }

    /// @notice Curator exit for budget that cannot or should not be traded. It goes straight to
    /// `vault` as rewards, with no sweep bounty: it is untraded yield, not profit.
    /// @param swapData As in `sweepProfits`: empty unless no route is fixed.
    function returnBudget(uint256 marketIdx, uint256 amount, bytes calldata swapData)
        external
        nonReentrant
        onlyCurator
    {
        _checkSwapData(swapData, curator);
        if (marketIdx >= allowedMarkets.length) revert MarketOutOfBounds();
        if (amount == 0) revert ZeroAmount();
        if (amount > marketBudget[marketIdx]) revert InsufficientBudget();
        marketBudget[marketIdx] -= amount;
        address kernelAddr = allowedMarkets[marketIdx].kernel;
        lane.withdrawCash(kernelAddr, amount, address(this));
        _sweepToVault(amount, swapData, 0);
        emit BudgetReturned(kernelAddr, amount);
    }

    /// @notice Called by `IndexYieldVault.harvest()`. Converts harvested shares into USDC and
    /// splits deposits across allowlisted kernels in proportion to live `weightBps`.
    function executeHarvest(
        address[] calldata tokensIn,
        uint256[] calldata amounts,
        bytes calldata
    ) external nonReentrant onlyVault returns (uint256) {
        (address[] memory tokens, uint256[] memory received) = _pullFees(tokensIn, amounts);
        (uint256 usdcAmount, uint256 swappedOut, uint256 swappedUsd) =
            _swapBasketOnPool(poolId, tokens, received, usdc);
        if (usdcAmount == 0) revert NothingConverted();
        _enforceSwapFloor(swappedUsd, usdc, swappedOut);

        _distributeToKernels(usdcAmount);
        emit HarvestFundedForecast(usdcAmount);
        return 0;
    }

    /// @notice Permissionless per-market roll spending `tradeFractionBps` of that market's own
    /// budget (its weighted share of every harvest), strictly in the locked `instrument`.
    function rollMarket(uint256 marketIdx)
        external
        nonReentrant
        returns (bytes32 primaryId, bytes32 secondaryId, uint96 feeUsdc)
    {
        if (marketIdx >= allowedMarkets.length) revert MarketOutOfBounds();
        if (weightBps[marketIdx] == 0) revert InsufficientBudget();
        uint64 prev = lastMarketRollTime[marketIdx];
        if (prev != 0) {
            if (block.timestamp < uint256(prev) + uint256(actionCooldown)) {
                revert CooldownActive();
            }
        }

        IForecastExecutionLane.MarketRef memory m = allowedMarkets[marketIdx];
        feeUsdc = _computeMarketFee(marketIdx, m.kernel);
        marketBudget[marketIdx] -= feeUsdc;
        lastMarketRollTime[marketIdx] = uint64(block.timestamp);
        (primaryId, secondaryId) = lane.openPosition(m, instrument, feeUsdc, lifetime, band);
        emit MarketTicketRolled(marketIdx, msg.sender, primaryId, secondaryId, feeUsdc);
    }

    function closePosition(uint256 marketIdx, bytes32 positionId, uint256 keep)
        external
        nonReentrant
        onlyCurator
    {
        if (marketIdx >= allowedMarkets.length) revert MarketOutOfBounds();
        lane.closePosition(allowedMarkets[marketIdx], positionId, keep);
        emit PositionClosed(marketIdx, positionId, keep);
    }

    /// @dev Always the full balance, so a caller cannot split it into dust receipts.
    function queueInside(uint256 marketIdx) external nonReentrant returns (uint256 receiptId) {
        if (marketIdx >= allowedMarkets.length) revert MarketOutOfBounds();
        IForecastExecutionLane.MarketRef memory m = allowedMarkets[marketIdx];
        uint256 toQueue = lane.insideOf(m.kernel, m.marketId);
        if (toQueue == 0) revert NothingToQueue();
        receiptId = lane.queueInside(m.kernel, m.marketId, toQueue);
        emit InsideQueued(marketIdx, msg.sender, toQueue, receiptId);
    }

    function collectReceipt(uint256 marketIdx, uint256 receiptId)
        external
        nonReentrant
        returns (uint256 collected)
    {
        if (marketIdx >= allowedMarkets.length) revert MarketOutOfBounds();
        IForecastExecutionLane.MarketRef memory m = allowedMarkets[marketIdx];
        if (lane.availableReceipt(m.kernel, m.marketId, receiptId) == 0) {
            revert NothingToCollect();
        }
        collected = lane.collectReceipt(m.kernel, m.marketId, receiptId);
        emit ReceiptCollected(marketIdx, msg.sender, receiptId, collected);
    }

    function approveInsideSale(
        uint256 marketIdx,
        address buyer,
        uint256 minPriceWad,
        uint256 deadline
    ) external nonReentrant onlyCurator returns (uint256 nonce, bytes32 digest) {
        if (marketIdx >= allowedMarkets.length) revert MarketOutOfBounds();
        if (minPriceWad < minSalePriceWad) revert PriceBelowFloor();
        IForecastExecutionLane.MarketRef memory m = allowedMarkets[marketIdx];
        (nonce, digest) =
            lane.approveInsideSale(m.kernel, m.marketId, buyer, minPriceWad, deadline);
        emit InsideSaleApproved(marketIdx, buyer, minPriceWad, nonce, deadline, digest);
    }

    function revokeInsideSale(bytes32 digest) external nonReentrant onlyCurator {
        uint256 nonce = lane.revokeInsideSale(digest);
        emit InsideSaleRevoked(nonce, digest);
    }

    /// @notice Permissionless profit skim on any allowlisted kernel.
    function skimProfits(address kernelAddr)
        external
        nonReentrant
        returns (uint256 toVaultUsdc, uint256 compoundedUsdc)
    {
        if (!isAllowedKernel[kernelAddr]) revert KernelNotAllowed();
        uint256 liveCash = lane.cashOf(kernelAddr);
        uint256 curBudget = kernelBudget(kernelAddr);
        if (liveCash <= curBudget) revert NothingToSkim();
        uint256 realized = liveCash - curBudget;
        if (realized < minSkimUsdc) revert NothingToSkim();

        // With no weighted market left on this kernel nothing can be compounded.
        compoundedUsdc = _creditKernel(kernelAddr, realized - realized * profitSkimBps / 10_000);
        toVaultUsdc = realized - compoundedUsdc;
        if (toVaultUsdc != 0) lane.withdrawCash(kernelAddr, toVaultUsdc, address(this));
        emit ProfitsSkimmed(kernelAddr, msg.sender, toVaultUsdc, compoundedUsdc);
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
        uint256 available = usdc.balanceOf(address(this));
        if (maxAmount != 0) {
            if (maxAmount < available) {
                if (maxAmount < minSkimUsdc) revert InvalidParams();
                available = maxAmount;
            }
        }
        if (available == 0) revert NothingToSweep();
        return _sweepToVault(available, swapData, sweepBountyBps);
    }

    function _sweepToVault(uint256 amount, bytes memory swapData, uint256 bountyBps)
        internal
        returns (uint256 rewardSent, uint256 keeperPaid)
    {
        uint256 outAmount = _convertProfit(amount, swapData);
        if (outAmount == 0) revert NothingConverted();

        keeperPaid = outAmount * bountyBps / 10_000;
        if (keeperPaid != 0) rewardToken.safeTransfer(msg.sender, keeperPaid);

        rewardSent = outAmount - keeperPaid;
        rewardToken.safeTransfer(vault, rewardSent);
        IIndexYieldVault(vault).syncRewards();
        emit ProfitsSwept(msg.sender, amount, rewardSent, keeperPaid);
    }

    function _computeMarketFee(uint256 marketIdx, address kernelAddr)
        internal
        view
        returns (uint96)
    {
        uint256 liveCash = lane.cashOf(kernelAddr);
        uint256 curBudget = marketBudget[marketIdx];
        uint256 avail = liveCash < curBudget ? liveCash : curBudget;
        if (avail < minTradeFeeUsdc) revert InsufficientBudget();

        uint256 rawFee = avail * tradeFractionBps / 10_000;
        if (rawFee < minTradeFeeUsdc) rawFee = minTradeFeeUsdc;
        if (maxTradeFeeUsdc != 0) {
            if (rawFee > maxTradeFeeUsdc) rawFee = maxTradeFeeUsdc;
        }
        if (rawFee > avail) rawFee = avail;
        if (rawFee > type(uint96).max) rawFee = type(uint96).max;
        return uint96(rawFee);
    }

    /// @dev Books `amount` of USDC already on `kernelAddr` into its markets by weight; rounding
    /// dust goes to the last weighted one. Returns 0 when none of them has a weight.
    function _creditKernel(address kernelAddr, uint256 amount) internal returns (uint256) {
        uint256 count = allowedMarkets.length;
        uint256 weightSum;
        uint256 last;
        for (uint256 i; i < count; i++) {
            if (allowedMarkets[i].kernel != kernelAddr) continue;
            if (weightBps[i] == 0) continue;
            weightSum += weightBps[i];
            last = i;
        }
        if (weightSum == 0) return 0;
        uint256 remaining = amount;
        for (uint256 i; i < last; i++) {
            if (allowedMarkets[i].kernel != kernelAddr) continue;
            uint256 part = amount * weightBps[i] / weightSum;
            marketBudget[i] += part;
            remaining -= part;
        }
        marketBudget[last] += remaining;
        return amount;
    }

    function _distributeToKernels(uint256 totalUsdc) internal {
        uint256 count = allowedMarkets.length;
        uint256 remaining = totalUsdc;
        uint256 lastNonZero;
        for (uint256 i; i < count; i++) {
            if (weightBps[i] != 0) lastNonZero = i;
        }
        for (uint256 i; i < count; i++) {
            uint16 w = weightBps[i];
            if (w == 0) continue;
            uint256 part = i == lastNonZero ? remaining : totalUsdc * w / 10_000;
            if (part == 0) continue;
            remaining -= part;
            usdc.safeApproveWithRetry(address(lane), part);
            lane.depositCash(allowedMarkets[i].kernel, part);
            usdc.safeApprove(address(lane), 0);
            marketBudget[i] += part;
        }
    }

    function _convertProfit(uint256 available, bytes memory swapData)
        internal
        returns (uint256 outAmount)
    {
        if (rewardToken == usdc) return available;
        uint256 usdVal = oracle.valueUsd(usdc, available);
        if (address(spotSwapAdapter) != address(0)) {
            if (swapData.length == 0) swapData = swapRoute;
            uint256 minOut = _minOutputFromUsd(usdVal, rewardToken);
            return
                _swapViaAdapter(spotSwapAdapter, usdc, rewardToken, available, minOut, swapData);
        }
        outAmount = _swapExactIn(spotSwapPoolId, usdc, rewardToken, available);
        _enforceOracleFloor(usdVal, rewardToken, outAmount);
    }

    function _initMarkets(
        IForecastExecutionLane.MarketRef[] memory list,
        uint16[] memory weights,
        uint16 maxW,
        IForecastExecutionLane.Instrument inst
    ) internal {
        uint256 count = list.length;
        if (count < MIN_MARKETS) revert InvalidMarkets();
        if (count > MAX_MARKETS) revert InvalidMarkets();
        if (weights.length != count) revert InvalidWeights();

        uint256 sum;
        for (uint256 i; i < count; i++) {
            IForecastExecutionLane.MarketRef memory m = list[i];
            if (!lane.validateMarket(m)) revert InvalidMarkets();
            if (!lane.validateTicket(m, lifetime, band)) revert InvalidParams();
            if (m.kind == IForecastExecutionLane.KernelKind.SHORT_VOL_BUTTERFLY) {
                if (inst != IForecastExecutionLane.Instrument.BUTTERFLY) {
                    revert InvalidMarkets();
                }
            } else {
                if (inst == IForecastExecutionLane.Instrument.BUTTERFLY) {
                    revert InvalidMarkets();
                }
            }
            bytes32 key = keccak256(abi.encode(m.kernel, m.marketId));
            if (seenMarketKey[key]) revert InvalidMarkets();
            if (weights[i] > maxW) revert InvalidWeights();

            seenMarketKey[key] = true;
            isAllowedKernel[m.kernel] = true;
            allowedMarkets.push(m);
            weightBps.push(weights[i]);
            sum += weights[i];
        }
        if (sum != 10_000) revert InvalidWeights();
    }

    function _validateConfig(MultiDirectionalConfig memory cfg) internal view {
        if (cfg.curator == address(0)) revert ZeroAddress();
        if (address(cfg.lane) == address(0)) revert ZeroAddress();
        if (cfg.rewardToken == address(0)) revert ZeroAddress();
        if (cfg.maxMarketWeightBps == 0) revert InvalidWeights();
        if (cfg.maxMarketWeightBps > 10_000) revert InvalidWeights();
        if (cfg.lifetime == 0) revert InvalidParams();
        if (cfg.instrument == IForecastExecutionLane.Instrument.BUTTERFLY) {
            if (cfg.band == 0) revert InvalidParams();
        }
        if (cfg.tradeFractionBps == 0) revert InvalidParams();
        if (cfg.tradeFractionBps > 10_000) revert InvalidParams();
        if (cfg.minTradeFeeUsdc == 0) revert InvalidParams();
        if (cfg.maxTradeFeeUsdc != 0) {
            if (cfg.maxTradeFeeUsdc < cfg.minTradeFeeUsdc) revert InvalidParams();
        }
        if (cfg.profitSkimBps == 0) revert InvalidParams();
        if (cfg.profitSkimBps > 10_000) revert InvalidParams();
        if (cfg.minSkimUsdc == 0) revert InvalidParams();
        if (cfg.minSalePriceWad < MIN_SALE_FLOOR_WAD) revert InvalidParams();
        if (cfg.minSalePriceWad > WAD) revert InvalidParams();
        if (cfg.sweepBountyBps > MAX_SWEEP_BOUNTY_BPS) revert InvalidParams();
        if (cfg.actionCooldown < MIN_ACTION_COOLDOWN) revert InvalidParams();
        if (cfg.actionCooldown > MAX_ACTION_COOLDOWN) revert InvalidParams();
        if (cfg.rewardToken != cfg.lane.usdc()) {
            bool hasPool = cfg.spotSwapPool != address(0);
            bool hasAdapter = address(cfg.spotSwapAdapter) != address(0);
            if (!hasPool) {
                if (!hasAdapter) revert ZeroAddress();
            }
            if (hasPool) {
                if (hasAdapter) revert InvalidParams();
            }
        }
    }
}
