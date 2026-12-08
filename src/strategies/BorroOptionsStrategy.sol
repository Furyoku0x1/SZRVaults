// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IBorroOptionsDesk } from "../interfaces/IBorroOptionsDesk.sol";
import { IHyperCoreOracle } from "../interfaces/IHyperCoreOracle.sol";
import { IIndexYieldVault } from "../interfaces/IIndexYieldVault.sol";
import { IChainlinkAggregator } from "../oracles/ChainlinkOracle.sol";
import { BaseAccumulationStrategy } from "./BaseAccumulationStrategy.sol";

/// @notice Yield-funded weekly stock options strategy for Borro Markets `OptionsDesk` on
/// Robinhood Chain.
/// @dev Converts harvested `IndexPool` yield into `USDG` (oracle-bounded) to buy calls or puts
/// strictly within immutable strike, expiry, and max-premium guardrails. ITM settlement payouts
/// (`bSPY`/`bNVDA` vault shares for calls; `USDG` or `steakUSDG` for puts) stream directly back
/// to `IndexYieldVault` depositors while depositors' index principal remains untouched.
contract BorroOptionsStrategy is BaseAccumulationStrategy {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    struct OptionsConfig {
        address indexPool;
        IHyperCoreOracle oracle;
        uint16 maxSlippageBps;
        address curator;
        IBorroOptionsDesk optionsDesk;
        address stockFeed;
        uint64 feedMaxAge;
        bool isCall;
        bool payoutAsShares;
        uint64 minExpiryBuffer;
        uint64 maxExpiryHorizon;
        uint32 minStrikeBps;
        uint32 maxStrikeBps;
        uint16 maxPremiumBps;
        uint16 claimBountyBps;
    }

    uint16 public constant MAX_PREMIUM_BPS = 2_500;
    uint16 public constant MAX_CLAIM_BOUNTY_BPS = 500;
    uint256 internal constant UNIT = 1e18;
    bytes4 internal constant ERC1155_RECEIVED = 0xf23a6e61;
    bytes4 internal constant ERC1155_BATCH_RECEIVED = 0xbc197c81;

    IBorroOptionsDesk public immutable optionsDesk;
    address public immutable usdg;
    address public immutable stockFeed;
    address public immutable stockVault;
    address public immutable rewardToken;
    uint64 public immutable feedMaxAge;
    bool public immutable isCall;
    bool public immutable payoutAsShares;
    uint64 public immutable minExpiryBuffer;
    uint64 public immutable maxExpiryHorizon;
    uint32 public immutable minStrikeBps;
    uint32 public immutable maxStrikeBps;
    uint16 public immutable maxPremiumBps;

    address public curator;
    address public nominee;
    uint16 public claimBountyBps;
    uint256 public optionBudgetUsdg;
    mapping(uint256 orderId => bool) public activeBids;

    error NotCurator();
    error InvalidStockFeed();
    error InvalidParams();
    error InvalidOrder();
    error ExpiryOutOfBounds();
    error StrikeOutOfBounds();
    error PremiumTooHigh();
    error StaleFeed();
    error InsufficientBudget();
    error NotActiveBid();
    error BidNotExpired();
    error NothingToClaim();
    error SeriesNotSettled();

    event CuratorNominated(address indexed next);
    event CuratorSet(address indexed next);
    event ClaimBountyLowered(uint16 newBountyBps);
    event BudgetFunded(uint256 yieldShares, uint256 usdgAdded, uint256 totalBudget);
    event AskFilled(
        uint256 indexed orderId, bytes32 indexed seriesId, uint128 units, uint256 premiumPaid
    );
    event BidPosted(
        uint256 indexed orderId,
        uint64 expiry,
        uint128 strike,
        uint128 units,
        uint128 premiumPerUnit,
        uint256 lockedUsdg
    );
    event BidCancelled(uint256 indexed orderId, uint256 usdgReturned);
    event OptionClaimed(
        bytes32 indexed seriesId,
        address indexed keeper,
        uint256 units,
        uint256 rewardSent,
        uint256 keeperPaid
    );

    constructor(OptionsConfig memory cfg)
        BaseAccumulationStrategy(cfg.indexPool, cfg.oracle, cfg.maxSlippageBps)
    {
        _validateConfig(cfg);
        (, address sVault, bool allowed) = cfg.optionsDesk.stocks(cfg.stockFeed);
        if (!allowed) revert InvalidStockFeed();
        // Strike and premium bounds assume an 8-decimal USD feed.
        if (IChainlinkAggregator(cfg.stockFeed).decimals() != 8) revert InvalidStockFeed();
        if (sVault == address(0)) revert InvalidStockFeed();

        address usdgAddr = cfg.optionsDesk.usdg();
        address rewardAddr;
        if (cfg.isCall) {
            rewardAddr = sVault;
        } else {
            rewardAddr = cfg.payoutAsShares ? cfg.optionsDesk.usdgVault() : usdgAddr;
        }

        optionsDesk = cfg.optionsDesk;
        usdg = usdgAddr;
        stockFeed = cfg.stockFeed;
        stockVault = sVault;
        rewardToken = rewardAddr;
        feedMaxAge = cfg.feedMaxAge;
        isCall = cfg.isCall;
        payoutAsShares = cfg.payoutAsShares;
        minExpiryBuffer = cfg.minExpiryBuffer;
        maxExpiryHorizon = cfg.maxExpiryHorizon;
        minStrikeBps = cfg.minStrikeBps;
        maxStrikeBps = cfg.maxStrikeBps;
        maxPremiumBps = cfg.maxPremiumBps;
        curator = cfg.curator;
        claimBountyBps = cfg.claimBountyBps;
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

    function lowerClaimBounty(uint16 nextBountyBps) external onlyCurator {
        if (nextBountyBps > claimBountyBps) revert InvalidParams();
        claimBountyBps = nextBountyBps;
        emit ClaimBountyLowered(nextBountyBps);
    }

    /// @notice Converts harvested `IndexPool` shares into `USDG` for buying options.
    /// @dev `strategyData` is ignored: harvests are permissionless, and letting the caller pick
    /// an ask let anyone sell the strategy a worthless option at the premium cap.
    function executeHarvest(uint256 yieldShares, bytes calldata)
        external
        nonReentrant
        onlyVault
        returns (uint256)
    {
        if (yieldShares == 0) revert ZeroAmount();
        (address[] memory tokens, uint256[] memory received) = _exitIndexPool(yieldShares);
        (uint256 usdgOut, uint256 swappedOut, uint256 swappedUsd) =
            _swapBasketOnPool(indexPool, tokens, received, usdg);
        if (usdgOut == 0) revert NothingConverted();
        _enforceSwapFloor(swappedUsd, usdg, swappedOut);

        optionBudgetUsdg += usdgOut;
        emit BudgetFunded(yieldShares, usdgOut, optionBudgetUsdg);
        return 0;
    }

    /// @notice Curator fill of a resting ask on `OptionsDesk` within immutable guardrails. The
    /// guardrails cap premium as a share of spot, not against fair value, so choosing which ask
    /// to fill is a curator decision.
    function buyAsk(uint256 orderId, uint128 units) external nonReentrant onlyCurator {
        _buyAsk(orderId, units);
    }

    /// @notice Curator resting bid on `OptionsDesk`, still enforcing all immutable strike, expiry,
    /// and max-premium guardrails.
    function postOptionBid(uint64 expiry, uint128 strike, uint128 units, uint128 premiumPerUnit)
        external
        nonReentrant
        onlyCurator
        returns (uint256 orderId)
    {
        if (units == 0) revert ZeroAmount();
        _checkOptionBounds(expiry, strike, premiumPerUnit);
        uint256 locked = uint256(units).fullMulDiv(uint256(premiumPerUnit), UNIT);
        if (locked == 0) revert ZeroAmount();
        if (locked > optionBudgetUsdg) revert InsufficientBudget();

        optionBudgetUsdg -= locked;
        usdg.safeApproveWithRetry(address(optionsDesk), locked);
        orderId = optionsDesk.postBid(stockFeed, expiry, strike, isCall, units, premiumPerUnit);
        usdg.safeApprove(address(optionsDesk), 0);
        activeBids[orderId] = true;
        emit BidPosted(orderId, expiry, strike, units, premiumPerUnit, locked);
    }

    /// @notice Cancels a resting bid (curator anytime; anyone after expiry) and returns unlocked
    /// `USDG` to `optionBudgetUsdg`.
    function cancelBid(uint256 orderId) external nonReentrant returns (uint256 returnedUsdg) {
        if (!activeBids[orderId]) revert NotActiveBid();
        IBorroOptionsDesk.Order memory order = optionsDesk.orderOf(orderId);
        if (msg.sender != curator) {
            IBorroOptionsDesk.Series memory sr = optionsDesk.seriesOf(order.series);
            if (block.timestamp < sr.expiry) revert BidNotExpired();
        }
        activeBids[orderId] = false;
        uint256 beforeBal = usdg.balanceOf(address(this));
        optionsDesk.cancel(orderId);
        uint256 afterBal = usdg.balanceOf(address(this));
        if (afterBal > beforeBal) {
            returnedUsdg = afterBal - beforeBal;
            optionBudgetUsdg += returnedUsdg;
        }
        emit BidCancelled(orderId, returnedUsdg);
    }

    /// @notice Permissionless settlement & claim for an expired option series. Streams ITM payouts
    /// directly back to `IndexYieldVault` (and burns worthless OTM tokens cleanly).
    function claimPayout(bytes32 seriesId, uint80 settleRoundId)
        external
        nonReentrant
        returns (uint256 rewardSent, uint256 keeperPaid)
    {
        IBorroOptionsDesk.Series memory sr = optionsDesk.seriesOf(seriesId);
        // Only this strategy's own mandate: a foreign series pays in a different token.
        if (sr.feed != stockFeed) revert InvalidOrder();
        if (sr.isCall != isCall) revert InvalidOrder();
        if (!sr.settled) {
            if (settleRoundId == 0) revert SeriesNotSettled();
            optionsDesk.settle(seriesId, settleRoundId);
        }
        uint256 units = optionsDesk.balanceOf(address(this), uint256(seriesId));
        if (units == 0) revert NothingToClaim();

        // Pay out what actually arrived, never the desk's reported figure.
        uint256 beforeBal = rewardToken.balanceOf(address(this));
        optionsDesk.claim(seriesId, units, payoutAsShares);
        uint256 paid = rewardToken.balanceOf(address(this)) - beforeBal;
        if (paid != 0) {
            keeperPaid = paid * claimBountyBps / 10_000;
            if (keeperPaid != 0) rewardToken.safeTransfer(msg.sender, keeperPaid);
            rewardSent = paid - keeperPaid;
            rewardToken.safeTransfer(vault, rewardSent);
            IIndexYieldVault(vault).syncRewards();
        }
        emit OptionClaimed(seriesId, msg.sender, units, rewardSent, keeperPaid);
    }

    function onERC1155Received(address, address, uint256, uint256, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        return ERC1155_RECEIVED;
    }

    function onERC1155BatchReceived(
        address,
        address,
        uint256[] calldata,
        uint256[] calldata,
        bytes calldata
    ) external pure returns (bytes4) {
        return ERC1155_BATCH_RECEIVED;
    }

    function _buyAsk(uint256 orderId, uint128 units) internal {
        if (units == 0) revert ZeroAmount();
        IBorroOptionsDesk.Order memory order = optionsDesk.orderOf(orderId);
        if (!order.isAsk) revert InvalidOrder();
        if (order.units < units) revert InvalidOrder();

        IBorroOptionsDesk.Series memory sr = optionsDesk.seriesOf(order.series);
        if (sr.feed != stockFeed) revert InvalidOrder();
        if (sr.isCall != isCall) revert InvalidOrder();
        if (sr.settled) revert InvalidOrder();
        _checkOptionBounds(sr.expiry, sr.strike, order.premium);

        uint256 cost = uint256(units).fullMulDiv(uint256(order.premium), UNIT);
        if (cost == 0) revert ZeroAmount();
        if (cost > optionBudgetUsdg) revert InsufficientBudget();
        if (cost > type(uint128).max) revert InvalidOrder();

        optionBudgetUsdg -= cost;
        usdg.safeApproveWithRetry(address(optionsDesk), cost);
        optionsDesk.fillAsk(orderId, units, uint128(cost));
        usdg.safeApprove(address(optionsDesk), 0);
        emit AskFilled(orderId, order.series, units, cost);
    }

    function _checkOptionBounds(uint64 expiry, uint128 strike, uint128 premiumPerUnit)
        internal
        view
    {
        if (expiry < block.timestamp + minExpiryBuffer) revert ExpiryOutOfBounds();
        if (expiry > block.timestamp + maxExpiryHorizon) revert ExpiryOutOfBounds();

        (, int256 answer,, uint256 updatedAt,) =
            IChainlinkAggregator(stockFeed).latestRoundData();
        if (answer <= 0) revert StaleFeed();
        if (updatedAt == 0) revert StaleFeed();
        if (block.timestamp > updatedAt + feedMaxAge) revert StaleFeed();

        uint256 spot8 = uint256(answer);
        uint256 minStrike = spot8.fullMulDiv(minStrikeBps, 10_000);
        uint256 maxStrike = spot8.fullMulDiv(maxStrikeBps, 10_000);
        if (uint256(strike) < minStrike) revert StrikeOutOfBounds();
        if (uint256(strike) > maxStrike) revert StrikeOutOfBounds();

        // Spot is 8 decimals; `premiumPerUnit` is 6-decimal USDG (spot6 = spot8 / 100).
        uint256 maxPrem = spot8.fullMulDiv(maxPremiumBps, 1_000_000);
        if (uint256(premiumPerUnit) > maxPrem) revert PremiumTooHigh();
    }

    function _validateConfig(OptionsConfig memory cfg) internal pure {
        if (cfg.curator == address(0)) revert ZeroAddress();
        if (address(cfg.optionsDesk) == address(0)) revert ZeroAddress();
        if (cfg.stockFeed == address(0)) revert ZeroAddress();
        if (cfg.feedMaxAge == 0) revert InvalidParams();
        if (cfg.maxExpiryHorizon <= cfg.minExpiryBuffer) revert InvalidParams();
        if (cfg.minStrikeBps == 0) revert InvalidParams();
        if (cfg.maxStrikeBps < cfg.minStrikeBps) revert InvalidParams();
        if (cfg.maxPremiumBps == 0) revert InvalidParams();
        if (cfg.maxPremiumBps > MAX_PREMIUM_BPS) revert InvalidParams();
        if (cfg.claimBountyBps > MAX_CLAIM_BOUNTY_BPS) revert InvalidParams();
    }
}
