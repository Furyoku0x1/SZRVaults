// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IForecastExecutionLane } from "../interfaces/IForecastExecutionLane.sol";
import { IIndexYieldVault } from "../interfaces/IIndexYieldVault.sol";
import { IPriceOracle } from "../interfaces/IPriceOracle.sol";
import { ISwapAdapter } from "../interfaces/ISwapAdapter.sol";
import { BaseAccumulationStrategy } from "./BaseAccumulationStrategy.sol";

/// @notice Autonomous single-market, single-instrument Forecast Protocol options strategy
/// (Long, Short, Straddle, or Short-Vol Butterfly) over `IForecastExecutionLane`.
/// @dev Mirrors `PerpRatchetStrategy`: depositors' `IndexPool` principal never leaves
/// `IndexYieldVault`. Harvested yield converts to USDC and funds Forecast cash; permissionless
/// `roll()` opens fixed-spec tickets on a cooldown cadence, permissionless `queueInside()` /
/// `collectReceipt()` / `skimProfits()` / `sweepProfits()` monetize winning `INSIDE` claims and
/// stream payouts (in USDC or spot `rewardToken`) back to vault depositors. Curator can optionally
/// approve floor-guarded ERC-1271 instant `INSIDE` sales (`>= minSalePriceWad`) or close Long Vol
/// positions early.
contract ForecastSingleStrategy is BaseAccumulationStrategy {
    using SafeTransferLib for address;

    struct SingleConfig {
        address indexPool;
        IPriceOracle oracle;
        uint16 maxSlippageBps;
        address curator;
        IForecastExecutionLane lane;
        IForecastExecutionLane.MarketRef market;
        IForecastExecutionLane.Instrument instrument;
        address rewardToken;
        address spotSwapPool;
        ISwapAdapter spotSwapAdapter;
        bytes swapRoute;
        uint32 lifetime;
        uint64 band;
        uint16 tradeFractionBps;
        uint96 minTradeFeeUsdc;
        uint96 maxTradeFeeUsdc;
        uint16 profitSkimBps;
        uint96 minSkimUsdc;
        uint256 minSalePriceWad;
        uint16 sweepBountyBps;
        uint64 actionCooldown;
    }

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

    IForecastExecutionLane.KernelKind public immutable kernelKind;
    address public immutable kernel;
    uint64 public immutable marketId;
    IForecastExecutionLane.Instrument public immutable instrument;
    uint32 public immutable lifetime;
    uint64 public immutable band;

    uint16 public immutable tradeFractionBps;
    uint96 public immutable minTradeFeeUsdc;
    uint96 public immutable maxTradeFeeUsdc;
    uint16 public immutable profitSkimBps;
    uint96 public immutable minSkimUsdc;
    uint256 public immutable minSalePriceWad;

    address public curator;
    address public nominee;
    uint16 public sweepBountyBps;
    uint64 public actionCooldown;

    uint64 public lastRollTime;
    uint256 public budgetUsdc;

    error NotCurator();
    error InvalidMarket();
    error InvalidParams();
    error CooldownActive();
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
    event HarvestFundedForecast(uint256 usdcAdded, uint256 totalBudget);
    event TicketRolled(
        address indexed keeper, bytes32 primaryId, bytes32 secondaryId, uint96 feeUsdc
    );
    event PositionClosed(bytes32 indexed positionId, uint256 keep);
    event InsideQueued(address indexed keeper, uint256 face, uint256 receiptId);
    event ReceiptCollected(
        address indexed keeper, uint256 indexed receiptId, uint256 collected
    );
    event InsideSaleApproved(
        address indexed buyer,
        uint256 minPriceWad,
        uint256 nonce,
        uint256 deadline,
        bytes32 digest
    );
    event InsideSaleRevoked(uint256 nonce, bytes32 digest);
    event ProfitsSkimmed(address indexed keeper, uint256 toVaultUsdc, uint256 compoundedUsdc);
    event BudgetReturned(address indexed kernel, uint256 amount);
    event ProfitsSwept(
        address indexed keeper, uint256 usdcSwept, uint256 rewardSent, uint256 keeperPaid
    );

    constructor(SingleConfig memory cfg)
        BaseAccumulationStrategy(cfg.indexPool, cfg.oracle, cfg.maxSlippageBps)
    {
        _validateConfig(cfg);
        if (!cfg.lane.validateMarket(cfg.market)) revert InvalidMarket();
        // A ticket the kernel would refuse can never be rolled, and harvests would keep
        // feeding a budget nothing spends.
        if (!cfg.lane.validateTicket(cfg.market, cfg.lifetime, cfg.band)) {
            revert InvalidParams();
        }
        lane = cfg.lane;
        usdc = cfg.lane.usdc();
        rewardToken = cfg.rewardToken;
        spotSwapPool = cfg.spotSwapPool;
        spotSwapPoolId = _poolId(cfg.spotSwapPool);
        spotSwapAdapter = cfg.spotSwapAdapter;
        if (cfg.swapRoute.length != 0) {
            _initSwapRoute(cfg.spotSwapAdapter, usdc, cfg.rewardToken, cfg.swapRoute);
        }
        kernelKind = cfg.market.kind;
        kernel = cfg.market.kernel;
        marketId = cfg.market.marketId;
        instrument = cfg.instrument;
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
    }

    modifier onlyCurator() {
        if (msg.sender != curator) revert NotCurator();
        _;
    }

    function outputToken() external view returns (address) {
        return rewardToken;
    }

    function marketRef() public view returns (IForecastExecutionLane.MarketRef memory) {
        return IForecastExecutionLane.MarketRef({
            kind: kernelKind, kernel: kernel, marketId: marketId
        });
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

    /// @notice Called by `IndexYieldVault.harvest()`. Converts harvested shares into USDC and
    /// deposits into Forecast `cashOf(lane)`.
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

        usdc.safeApproveWithRetry(address(lane), usdcAmount);
        lane.depositCash(kernel, usdcAmount);
        usdc.safeApprove(address(lane), 0);
        budgetUsdc += usdcAmount;
        emit HarvestFundedForecast(usdcAmount, budgetUsdc);
        return 0;
    }

    /// @notice Permissionless autonomous roll: spends `tradeFractionBps` of available budget
    /// (clamped to `[minTradeFeeUsdc, maxTradeFeeUsdc]`) to open the immutable Forecast ticket.
    function roll()
        external
        nonReentrant
        returns (bytes32 primaryId, bytes32 secondaryId, uint96 feeUsdc)
    {
        if (_coolingDown()) revert CooldownActive();
        uint256 liveCash = lane.cashOf(kernel);
        uint256 avail = liveCash < budgetUsdc ? liveCash : budgetUsdc;
        if (avail < minTradeFeeUsdc) revert InsufficientBudget();

        uint256 rawFee = avail * tradeFractionBps / 10_000;
        if (rawFee < minTradeFeeUsdc) rawFee = minTradeFeeUsdc;
        if (maxTradeFeeUsdc != 0) {
            if (rawFee > maxTradeFeeUsdc) rawFee = maxTradeFeeUsdc;
        }
        if (rawFee > avail) rawFee = avail;
        if (rawFee > type(uint96).max) rawFee = type(uint96).max;
        feeUsdc = uint96(rawFee);

        budgetUsdc -= feeUsdc;
        lastRollTime = uint64(block.timestamp);
        (primaryId, secondaryId) =
            lane.openPosition(marketRef(), instrument, feeUsdc, lifetime, band);
        emit TicketRolled(msg.sender, primaryId, secondaryId, feeUsdc);
    }

    /// @notice Optional curator early close on Long Vol kernels (disabled on Butterfly by kernel).
    function closePosition(bytes32 positionId, uint256 keep) external nonReentrant onlyCurator {
        lane.closePosition(marketRef(), positionId, keep);
        emit PositionClosed(positionId, keep);
    }

    /// @notice Permissionless FIFO submission of all settled `INSIDE` into Forecast's fee line.
    /// @dev Always the full balance, so a caller cannot split it into dust receipts.
    function queueInside() external nonReentrant returns (uint256 receiptId) {
        uint256 toQueue = lane.insideOf(kernel, marketId);
        if (toQueue == 0) revert NothingToQueue();
        receiptId = lane.queueInside(kernel, marketId, toQueue);
        emit InsideQueued(msg.sender, toQueue, receiptId);
    }

    /// @notice Permissionless collection of funded USDC from a queued Forecast receipt.
    function collectReceipt(uint256 receiptId)
        external
        nonReentrant
        returns (uint256 collected)
    {
        if (lane.availableReceipt(kernel, marketId, receiptId) == 0) revert NothingToCollect();
        collected = lane.collectReceipt(kernel, marketId, receiptId);
        emit ReceiptCollected(msg.sender, receiptId, collected);
    }

    /// @notice Curator standing ERC-1271 sale approval for instant `INSIDE` sale to Forecast Vault
    /// or any buyer, strictly bounded by immutable `minSalePriceWad`.
    function approveInsideSale(address buyer, uint256 minPriceWad, uint256 deadline)
        external
        nonReentrant
        onlyCurator
        returns (uint256 nonce, bytes32 digest)
    {
        if (minPriceWad < minSalePriceWad) revert PriceBelowFloor();
        (nonce, digest) = lane.approveInsideSale(kernel, marketId, buyer, minPriceWad, deadline);
        emit InsideSaleApproved(buyer, minPriceWad, nonce, deadline, digest);
    }

    function revokeInsideSale(bytes32 digest) external nonReentrant onlyCurator {
        uint256 nonce = lane.revokeInsideSale(digest);
        emit InsideSaleRevoked(nonce, digest);
    }

    /// @notice Curator exit for budget that cannot or should not be traded. It goes straight to
    /// `vault` as rewards, with no sweep bounty: it is untraded yield, not profit.
    /// @param swapData As in `sweepProfits`: empty unless no route is fixed.
    function returnBudget(uint256 amount, bytes calldata swapData)
        external
        nonReentrant
        onlyCurator
    {
        _checkSwapData(swapData, curator);
        if (amount == 0) revert ZeroAmount();
        if (amount > budgetUsdc) revert InsufficientBudget();
        budgetUsdc -= amount;
        lane.withdrawCash(kernel, amount, address(this));
        _sweepToVault(amount, swapData, 0);
        emit BudgetReturned(kernel, amount);
    }

    /// @notice Permissionless profit ratchet: splits realized payout USDC (`cashOf - budgetUsdc`)
    /// between `profitSkimBps` withdrawn for vault streaming and the remainder compounded into
    /// `budgetUsdc`.
    function skimProfits()
        external
        nonReentrant
        returns (uint256 toVaultUsdc, uint256 compoundedUsdc)
    {
        uint256 liveCash = lane.cashOf(kernel);
        uint256 curBudget = budgetUsdc;
        if (liveCash <= curBudget) revert NothingToSkim();
        uint256 realized = liveCash - curBudget;
        if (realized < minSkimUsdc) revert NothingToSkim();

        toVaultUsdc = realized * profitSkimBps / 10_000;
        compoundedUsdc = realized - toVaultUsdc;
        budgetUsdc = curBudget + compoundedUsdc;
        if (toVaultUsdc != 0) lane.withdrawCash(kernel, toVaultUsdc, address(this));
        emit ProfitsSkimmed(msg.sender, toVaultUsdc, compoundedUsdc);
    }

    /// @notice Permissionless sweep of withdrawn profit USDC into `IndexYieldVault` (directly or
    /// swapped to `rewardToken` via `spotSwapPool` / `spotSwapAdapter` under `IPriceOracle`).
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

    function _coolingDown() internal view returns (bool) {
        if (lastRollTime == 0) return false;
        return block.timestamp < uint256(lastRollTime) + uint256(actionCooldown);
    }

    function _validateConfig(SingleConfig memory cfg) internal view {
        if (cfg.curator == address(0)) revert ZeroAddress();
        if (address(cfg.lane) == address(0)) revert ZeroAddress();
        if (cfg.rewardToken == address(0)) revert ZeroAddress();
        if (cfg.lifetime == 0) revert InvalidParams();
        if (cfg.market.kind == IForecastExecutionLane.KernelKind.SHORT_VOL_BUTTERFLY) {
            if (cfg.instrument != IForecastExecutionLane.Instrument.BUTTERFLY) {
                revert InvalidParams();
            }
            if (cfg.band == 0) revert InvalidParams();
        } else {
            if (cfg.instrument == IForecastExecutionLane.Instrument.BUTTERFLY) {
                revert InvalidParams();
            }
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
