// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IForecastExecutionLane } from "../interfaces/IForecastExecutionLane.sol";
import { IIndexYieldVault } from "../interfaces/IIndexYieldVault.sol";
import { IPriceOracle } from "../interfaces/IPriceOracle.sol";
import { ISwapAdapter } from "../interfaces/ISwapAdapter.sol";
import { BaseAccumulationStrategy } from "./BaseAccumulationStrategy.sol";

/// @notice Multi-asset, **all-instruments** (Long, Short, Straddle, and Short-Vol Butterfly across
/// 24/7 crypto, market-hours equities, and butterfly kernels) curated Forecast Protocol strategy.
/// @dev Mirrors `MultiAssetLongShortPerpStrategy`: depositors' `IndexPool` principal never leaves
/// `IndexYieldVault`. Harvested yield funds isolated Forecast USDC cash across 1–12 allowlisted
/// markets. The curator actively opens Long / Short / Straddle / Butterfly positions and closes
/// Long Vol positions early strictly within immutable lifetime, band, per-trade fee, cooldown, and
/// `minSalePriceWad` guardrails. Keepers can permissionlessly `queueInside()`, `collectReceipt()`,
/// `skimProfits()`, and `sweepProfits()`; the curator can never withdraw cash outside `vault`.
contract ForecastMultiStrategy is BaseAccumulationStrategy {
    using SafeTransferLib for address;

    struct MultiConfig {
        address indexPool;
        IPriceOracle oracle;
        uint16 maxSlippageBps;
        address curator;
        IForecastExecutionLane lane;
        IForecastExecutionLane.MarketRef[] markets;
        address rewardToken;
        address spotSwapPool;
        ISwapAdapter spotSwapAdapter;
        uint32 minLifetime;
        uint32 maxLifetime;
        uint64 minBandWad;
        uint16 maxTradeBps;
        uint96 minTradeFeeUsdc;
        uint96 maxTradeFeeUsdc;
        uint16 profitSkimBps;
        uint96 minSkimUsdc;
        uint256 minSalePriceWad;
        uint16 sweepBountyBps;
        uint64 actionCooldown;
    }

    uint256 public constant MAX_MARKETS = 12;
    uint256 public constant WAD = 1e18;
    uint16 public constant MAX_SWEEP_BOUNTY_BPS = 500;
    uint64 public constant MIN_ACTION_COOLDOWN = 5;
    uint64 public constant MAX_ACTION_COOLDOWN = 7 days;

    IForecastExecutionLane public immutable lane;
    address public immutable usdc;
    address public immutable defaultKernel;
    address public immutable rewardToken;
    address public immutable spotSwapPool;
    ISwapAdapter public immutable spotSwapAdapter;

    uint32 public immutable minLifetime;
    uint32 public immutable maxLifetime;
    uint64 public immutable minBandWad;
    uint16 public immutable maxTradeBps;
    uint96 public immutable minTradeFeeUsdc;
    uint96 public immutable maxTradeFeeUsdc;
    uint16 public immutable profitSkimBps;
    uint96 public immutable minSkimUsdc;
    uint256 public immutable minSalePriceWad;

    IForecastExecutionLane.MarketRef[] internal allowedMarkets;
    mapping(address kernel => bool) public isAllowedKernel;
    mapping(address kernel => uint256) public kernelBudget;
    mapping(bytes32 key => bool) internal seenMarketKey;

    address public curator;
    address public nominee;
    uint16 public sweepBountyBps;
    uint64 public actionCooldown;
    uint64 public lastTradeTime;

    error NotCurator();
    error InvalidMarkets();
    error InvalidParams();
    error MarketOutOfBounds();
    error KernelNotAllowed();
    error CooldownActive();
    error LifetimeOutOfBounds();
    error BandTooNarrow();
    error FeeOutOfBounds();
    error InsufficientBudget();
    error NothingToQueue();
    error NothingToCollect();
    error NothingToSkim();
    error NothingToSweep();
    error PriceBelowFloor();

    event CuratorNominated(address indexed next);
    event CuratorSet(address indexed next);
    event ActionCooldownSet(uint64 cooldown);
    event SweepBountyLowered(uint16 bountyBps);
    event HarvestFundedForecast(
        uint256 yieldShares,
        address indexed kernel,
        uint256 usdcAdded,
        uint256 kernelBudgetAfter
    );
    event CashReallocated(address indexed fromKernel, address indexed toKernel, uint256 amount);
    event PositionOpened(
        uint256 indexed marketIdx,
        IForecastExecutionLane.Instrument instrument,
        bytes32 primaryId,
        bytes32 secondaryId,
        uint96 feeUsdc,
        uint32 lifetime,
        uint64 band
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
    event InsideSaleRevoked(uint256 indexed marketIdx, uint256 nonce, bytes32 digest);
    event ProfitsSkimmed(
        address indexed kernel,
        address indexed caller,
        uint256 toVaultUsdc,
        uint256 compoundedUsdc
    );
    event ProfitsSwept(
        address indexed keeper, uint256 usdcSwept, uint256 rewardSent, uint256 keeperPaid
    );

    constructor(MultiConfig memory cfg)
        BaseAccumulationStrategy(cfg.indexPool, cfg.oracle, cfg.maxSlippageBps)
    {
        _validateConfig(cfg);
        uint256 count = cfg.markets.length;
        if (count == 0) revert InvalidMarkets();
        if (count > MAX_MARKETS) revert InvalidMarkets();

        lane = cfg.lane;
        usdc = cfg.lane.usdc();
        defaultKernel = cfg.markets[0].kernel;
        rewardToken = cfg.rewardToken;
        spotSwapPool = cfg.spotSwapPool;
        spotSwapAdapter = cfg.spotSwapAdapter;
        minLifetime = cfg.minLifetime;
        maxLifetime = cfg.maxLifetime;
        minBandWad = cfg.minBandWad;
        maxTradeBps = cfg.maxTradeBps;
        minTradeFeeUsdc = cfg.minTradeFeeUsdc;
        maxTradeFeeUsdc = cfg.maxTradeFeeUsdc;
        profitSkimBps = cfg.profitSkimBps;
        minSkimUsdc = cfg.minSkimUsdc;
        minSalePriceWad = cfg.minSalePriceWad;
        curator = cfg.curator;
        sweepBountyBps = cfg.sweepBountyBps;
        actionCooldown = cfg.actionCooldown;

        for (uint256 i; i < count; i++) {
            IForecastExecutionLane.MarketRef memory m = cfg.markets[i];
            if (!lane.validateMarket(m)) revert InvalidMarkets();
            bytes32 key = keccak256(abi.encode(m.kernel, m.marketId));
            if (seenMarketKey[key]) revert InvalidMarkets();
            seenMarketKey[key] = true;
            isAllowedKernel[m.kernel] = true;
            allowedMarkets.push(m);
        }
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

    /// @notice Moves idle USDC budget strictly between two allowlisted Forecast kernels.
    function reallocateCash(address fromKernel, address toKernel, uint256 amount)
        external
        nonReentrant
        onlyCurator
    {
        if (!isAllowedKernel[fromKernel]) revert KernelNotAllowed();
        if (!isAllowedKernel[toKernel]) revert KernelNotAllowed();
        if (fromKernel == toKernel) revert InvalidParams();
        if (amount == 0) revert ZeroAmount();
        if (amount > kernelBudget[fromKernel]) revert InsufficientBudget();

        kernelBudget[fromKernel] -= amount;
        lane.withdrawCash(fromKernel, amount, address(this));
        usdc.safeApproveWithRetry(address(lane), amount);
        lane.depositCash(toKernel, amount);
        usdc.safeApprove(address(lane), 0);
        kernelBudget[toKernel] += amount;
        emit CashReallocated(fromKernel, toKernel, amount);
    }

    /// @notice Called by `IndexYieldVault.harvest()`. Converts harvested shares into USDC and
    /// deposits into `defaultKernel`.
    function executeHarvest(uint256 yieldShares, bytes calldata)
        external
        nonReentrant
        onlyVault
        returns (uint256)
    {
        if (yieldShares == 0) revert ZeroAmount();
        (address[] memory tokens, uint256[] memory received) = _exitIndexPool(yieldShares);
        (uint256 usdcAmount, uint256 swappedOut, uint256 swappedUsd) =
            _swapBasketOnPool(indexPool, tokens, received, usdc);
        if (usdcAmount == 0) revert NothingConverted();
        _enforceSwapFloor(swappedUsd, usdc, swappedOut);

        usdc.safeApproveWithRetry(address(lane), usdcAmount);
        lane.depositCash(defaultKernel, usdcAmount);
        usdc.safeApprove(address(lane), 0);
        kernelBudget[defaultKernel] += usdcAmount;
        emit HarvestFundedForecast(
            yieldShares, defaultKernel, usdcAmount, kernelBudget[defaultKernel]
        );
        return 0;
    }

    /// @notice Curator Long / Short / Straddle / Butterfly entry across any allowlisted market,
    /// strictly bounded by immutable lifetime, band, per-trade fee cap, and cooldown.
    function openPosition(
        uint256 marketIdx,
        IForecastExecutionLane.Instrument instrument,
        uint96 feeUsdc,
        uint32 lifetime,
        uint64 band
    ) external nonReentrant onlyCurator returns (bytes32 primaryId, bytes32 secondaryId) {
        if (marketIdx >= allowedMarkets.length) revert MarketOutOfBounds();
        if (_coolingDown()) revert CooldownActive();
        if (lifetime < minLifetime) revert LifetimeOutOfBounds();
        if (lifetime > maxLifetime) revert LifetimeOutOfBounds();

        IForecastExecutionLane.MarketRef memory m = allowedMarkets[marketIdx];
        if (m.kind == IForecastExecutionLane.KernelKind.SHORT_VOL_BUTTERFLY) {
            if (band < minBandWad) revert BandTooNarrow();
        }
        _checkFeeBounds(m.kernel, feeUsdc);

        kernelBudget[m.kernel] -= feeUsdc;
        lastTradeTime = uint64(block.timestamp);
        (primaryId, secondaryId) = lane.openPosition(m, instrument, feeUsdc, lifetime, band);
        emit PositionOpened(
            marketIdx, instrument, primaryId, secondaryId, feeUsdc, lifetime, band
        );
    }

    /// @notice Curator early close on Long Vol kernels (24/7 crypto and market-hours equities).
    function closePosition(uint256 marketIdx, bytes32 positionId, uint256 keep)
        external
        nonReentrant
        onlyCurator
    {
        if (marketIdx >= allowedMarkets.length) revert MarketOutOfBounds();
        lane.closePosition(allowedMarkets[marketIdx], positionId, keep);
        emit PositionClosed(marketIdx, positionId, keep);
    }

    /// @notice Permissionless FIFO submission of settled `INSIDE` into Forecast's fee line.
    function queueInside(uint256 marketIdx, uint256 face)
        external
        nonReentrant
        returns (uint256 receiptId)
    {
        if (marketIdx >= allowedMarkets.length) revert MarketOutOfBounds();
        IForecastExecutionLane.MarketRef memory m = allowedMarkets[marketIdx];
        uint256 avail = lane.insideOf(m.kernel, m.marketId);
        uint256 toQueue = face == 0 ? avail : face;
        if (toQueue == 0) revert NothingToQueue();
        if (toQueue > avail) toQueue = avail;
        receiptId = lane.queueInside(m.kernel, m.marketId, toQueue);
        emit InsideQueued(marketIdx, msg.sender, toQueue, receiptId);
    }

    /// @notice Permissionless collection of funded USDC from a queued Forecast receipt.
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

    /// @notice Curator ERC-1271 instant `INSIDE` sale approval strictly `>= minSalePriceWad`.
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

    function revokeInsideSale(uint256 marketIdx, uint256 nonce, bytes32 digest)
        external
        nonReentrant
        onlyCurator
    {
        if (marketIdx >= allowedMarkets.length) revert MarketOutOfBounds();
        lane.revokeInsideSale(allowedMarkets[marketIdx].kernel, nonce, digest);
        emit InsideSaleRevoked(marketIdx, nonce, digest);
    }

    /// @notice Permissionless profit skim on any allowlisted kernel. Realized payout USDC above
    /// `kernelBudget` splits `profitSkimBps` to vault streaming and the rest back to budget.
    function skimProfits(address kernelAddr)
        external
        nonReentrant
        returns (uint256 toVaultUsdc, uint256 compoundedUsdc)
    {
        if (!isAllowedKernel[kernelAddr]) revert KernelNotAllowed();
        uint256 liveCash = lane.cashOf(kernelAddr);
        uint256 curBudget = kernelBudget[kernelAddr];
        if (liveCash <= curBudget) revert NothingToSkim();
        uint256 realized = liveCash - curBudget;
        if (realized < minSkimUsdc) revert NothingToSkim();

        toVaultUsdc = realized * profitSkimBps / 10_000;
        compoundedUsdc = realized - toVaultUsdc;
        kernelBudget[kernelAddr] = curBudget + compoundedUsdc;
        if (toVaultUsdc != 0) lane.withdrawCash(kernelAddr, toVaultUsdc, address(this));
        emit ProfitsSkimmed(kernelAddr, msg.sender, toVaultUsdc, compoundedUsdc);
    }

    /// @notice Curator-initiated withdrawal of realized payouts strictly to `address(this)` (only
    /// sweepable to `vault`), never touching unspent `kernelBudget`.
    function withdrawProfit(address kernelAddr, uint256 amount)
        external
        nonReentrant
        onlyCurator
    {
        if (!isAllowedKernel[kernelAddr]) revert KernelNotAllowed();
        if (amount < minSkimUsdc) revert NothingToSkim();
        uint256 liveCash = lane.cashOf(kernelAddr);
        uint256 curBudget = kernelBudget[kernelAddr];
        if (liveCash < curBudget + amount) revert NothingToSkim();
        lane.withdrawCash(kernelAddr, amount, address(this));
        emit ProfitsSkimmed(kernelAddr, msg.sender, amount, 0);
    }

    function sweepProfits() external returns (uint256 rewardSent, uint256 keeperPaid) {
        return sweepProfits(0, "");
    }

    function sweepProfits(uint256 maxAmount, bytes memory swapData)
        public
        nonReentrant
        returns (uint256 rewardSent, uint256 keeperPaid)
    {
        uint256 available = usdc.balanceOf(address(this));
        if (maxAmount != 0) {
            if (maxAmount < available) {
                if (maxAmount < minSkimUsdc) revert InvalidParams();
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

    function _checkFeeBounds(address kernelAddr, uint96 feeUsdc) internal view {
        if (feeUsdc < minTradeFeeUsdc) revert FeeOutOfBounds();
        if (maxTradeFeeUsdc != 0) {
            if (feeUsdc > maxTradeFeeUsdc) revert FeeOutOfBounds();
        }
        uint256 liveCash = lane.cashOf(kernelAddr);
        uint256 curBudget = kernelBudget[kernelAddr];
        uint256 avail = liveCash < curBudget ? liveCash : curBudget;
        if (feeUsdc > avail) revert InsufficientBudget();
        uint256 maxPct = avail * maxTradeBps / 10_000;
        if (maxPct < minTradeFeeUsdc) maxPct = minTradeFeeUsdc;
        if (feeUsdc > maxPct) revert FeeOutOfBounds();
    }

    function _convertProfit(uint256 available, bytes memory swapData)
        internal
        returns (uint256 outAmount)
    {
        if (rewardToken == usdc) return available;
        uint256 usdVal = oracle.valueUsd(usdc, available);
        if (address(spotSwapAdapter) != address(0)) {
            uint256 minOut = _minOutputFromUsd(usdVal, rewardToken);
            return
                _swapViaAdapter(spotSwapAdapter, usdc, rewardToken, available, minOut, swapData);
        }
        outAmount = _swapExactIn(spotSwapPool, usdc, rewardToken, available);
        _enforceOracleFloor(usdVal, rewardToken, outAmount);
    }

    function _coolingDown() internal view returns (bool) {
        if (lastTradeTime == 0) return false;
        return block.timestamp < uint256(lastTradeTime) + uint256(actionCooldown);
    }

    function _validateConfig(MultiConfig memory cfg) internal view {
        if (cfg.curator == address(0)) revert ZeroAddress();
        if (address(cfg.lane) == address(0)) revert ZeroAddress();
        if (cfg.rewardToken == address(0)) revert ZeroAddress();
        if (cfg.minLifetime == 0) revert InvalidParams();
        if (cfg.maxLifetime < cfg.minLifetime) revert InvalidParams();
        if (cfg.maxTradeBps == 0) revert InvalidParams();
        if (cfg.maxTradeBps > 10_000) revert InvalidParams();
        if (cfg.minTradeFeeUsdc == 0) revert InvalidParams();
        if (cfg.maxTradeFeeUsdc != 0) {
            if (cfg.maxTradeFeeUsdc < cfg.minTradeFeeUsdc) revert InvalidParams();
        }
        if (cfg.profitSkimBps == 0) revert InvalidParams();
        if (cfg.profitSkimBps > 10_000) revert InvalidParams();
        if (cfg.minSkimUsdc == 0) revert InvalidParams();
        if (cfg.minSalePriceWad == 0) revert InvalidParams();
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
