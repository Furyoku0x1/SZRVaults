// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IPriceOracle } from "../interfaces/IPriceOracle.sol";

interface IChainlinkAggregator {
    function decimals() external view returns (uint8);
    function latestRoundData()
        external
        view
        returns (
            uint80 roundId,
            int256 answer,
            uint256 startedAt,
            uint256 updatedAt,
            uint80 answeredInRound
        );
}

interface IChainlinkToken {
    function decimals() external view returns (uint8);
}

interface IERC4626PricedVault {
    function asset() external view returns (address);
    function decimals() external view returns (uint8);
    function convertToAssets(uint256 shares) external view returns (uint256);
}

/// @notice Chain-agnostic EVM USD oracle implementing `IPriceOracle` for Robinhood Chain,
/// Arbitrum, Base, Optimism, Ethereum, and any other EVM chain without HyperCore precompiles.
/// @dev Supports three feed kinds:
///      1. `CHAINLINK`: any Chainlink / RedStone / API3 `AggregatorV3Interface` feed.
///      2. `FIXED_USD`: constant WAD USD price (e.g. `USDG`/`USDC` = `1e18`).
///      3. `ERC4626_VAULT`: 1-hop ERC-4626 share pricing (`convertToAssets(1 unit)` priced via
///         its underlying asset's `CHAINLINK` or `FIXED_USD` feed, e.g. `bSPY`, `lbcoreUSDG`,
///         `wstETH`, `sUSDS`).
contract ChainlinkOracle is IPriceOracle {
    using FixedPointMathLib for uint256;

    enum FeedKind {
        NONE,
        CHAINLINK,
        FIXED_USD,
        ERC4626_VAULT
    }

    struct Feed {
        FeedKind kind;
        address aggregator;
        address underlying;
        uint8 tokenDecimals;
        uint8 feedDecimals;
        uint64 maxAge;
        uint256 fixedPriceWad;
        /// `ERC4626_VAULT` only: highest `convertToAssets(1 share)` the feed will price.
        uint256 maxAssetsPerShare;
    }

    address public admin;
    address public nominee;
    mapping(address token => Feed) internal feeds;

    error NotAdmin();
    error ZeroAddress();
    error InvalidFeed();
    error InvalidDecimals();
    error InvalidPrice();
    error StalePrice();
    error RateAboveCap(uint256 assetsPerShare, uint256 maxAssetsPerShare);

    event AdminNominated(address indexed next);
    event AdminSet(address indexed next);
    event FeedSet(address indexed token, address indexed aggregator, uint64 maxAge);
    event FixedFeedSet(address indexed token, uint256 fixedPriceWad);
    event VaultFeedSet(address indexed vaultToken, address indexed underlying);

    constructor(address admin_) {
        if (admin_ == address(0)) revert ZeroAddress();
        admin = admin_;
    }

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin();
        _;
    }

    function nominateAdmin(address next) external onlyAdmin {
        nominee = next;
        emit AdminNominated(next);
    }

    function acceptAdmin() external {
        if (msg.sender != nominee) revert NotAdmin();
        admin = msg.sender;
        nominee = address(0);
        emit AdminSet(msg.sender);
    }

    function setFeed(address token, address aggregator, uint64 maxAge) external onlyAdmin {
        if (token == address(0)) revert ZeroAddress();
        if (aggregator == address(0)) revert ZeroAddress();
        if (maxAge == 0) revert InvalidFeed();
        uint8 tokenDec = IChainlinkToken(token).decimals();
        uint8 feedDec = IChainlinkAggregator(aggregator).decimals();
        if (tokenDec > 18) revert InvalidDecimals();
        if (feedDec > 18) revert InvalidDecimals();
        feeds[token] = Feed({
            kind: FeedKind.CHAINLINK,
            aggregator: aggregator,
            underlying: address(0),
            tokenDecimals: tokenDec,
            feedDecimals: feedDec,
            maxAge: maxAge,
            fixedPriceWad: 0,
            maxAssetsPerShare: 0
        });
        emit FeedSet(token, aggregator, maxAge);
    }

    function setFixedFeed(address token, uint256 fixedPriceWad) external onlyAdmin {
        if (token == address(0)) revert ZeroAddress();
        if (fixedPriceWad == 0) revert InvalidPrice();
        uint8 tokenDec = IChainlinkToken(token).decimals();
        if (tokenDec > 18) revert InvalidDecimals();
        feeds[token] = Feed({
            kind: FeedKind.FIXED_USD,
            aggregator: address(0),
            underlying: address(0),
            tokenDecimals: tokenDec,
            feedDecimals: 18,
            maxAge: 0,
            fixedPriceWad: fixedPriceWad,
            maxAssetsPerShare: 0
        });
        emit FixedFeedSet(token, fixedPriceWad);
    }

    /// @notice Configures an ERC-4626 share token priced via `convertToAssets` against an already
    /// configured `CHAINLINK` or `FIXED_USD` underlying feed (1-hop, non-recursive).
    /// @param maxAssetsPerShare Highest rate (underlying units per whole share) the feed will
    /// price; above it `priceUsd` reverts. The live rate can be pushed up by donating to the
    /// vault, which lowers the oracle floor of any swap that buys the share. The cap bounds
    /// that, but real yield reaches it too and the admin must then call this again, so a thin
    /// balance-based vault should still not be a swap output.
    function setVaultFeed(address vaultToken, uint256 maxAssetsPerShare) external onlyAdmin {
        if (vaultToken == address(0)) revert ZeroAddress();
        address underlying = IERC4626PricedVault(vaultToken).asset();
        if (underlying == address(0)) revert ZeroAddress();
        Feed memory base = feeds[underlying];
        if (base.kind == FeedKind.NONE) revert InvalidFeed();
        if (base.kind == FeedKind.ERC4626_VAULT) revert InvalidFeed();
        uint8 shareDec = IERC4626PricedVault(vaultToken).decimals();
        if (shareDec > 18) revert InvalidDecimals();
        uint256 rate = IERC4626PricedVault(vaultToken).convertToAssets(10 ** shareDec);
        if (rate == 0) revert InvalidPrice();
        if (maxAssetsPerShare < rate) revert RateAboveCap(rate, maxAssetsPerShare);
        feeds[vaultToken] = Feed({
            kind: FeedKind.ERC4626_VAULT,
            aggregator: address(0),
            underlying: underlying,
            tokenDecimals: shareDec,
            feedDecimals: base.tokenDecimals,
            maxAge: 0,
            fixedPriceWad: 0,
            maxAssetsPerShare: maxAssetsPerShare
        });
        emit VaultFeedSet(vaultToken, underlying);
    }

    function feedOf(address token) external view returns (Feed memory) {
        return feeds[token];
    }

    /// @inheritdoc IPriceOracle
    function priceUsd(address token) public view returns (uint256) {
        Feed memory entry = feeds[token];
        if (entry.kind == FeedKind.NONE) revert InvalidFeed();
        if (entry.kind == FeedKind.ERC4626_VAULT) {
            Feed memory base = feeds[entry.underlying];
            if (base.kind == FeedKind.NONE) revert InvalidFeed();
            if (base.kind == FeedKind.ERC4626_VAULT) revert InvalidFeed();
            uint256 assetsPerShare =
                IERC4626PricedVault(token).convertToAssets(10 ** entry.tokenDecimals);
            if (assetsPerShare == 0) revert InvalidPrice();
            if (assetsPerShare > entry.maxAssetsPerShare) {
                revert RateAboveCap(assetsPerShare, entry.maxAssetsPerShare);
            }
            uint256 basePx = _directPriceUsd(base);
            return assetsPerShare.fullMulDiv(basePx, 10 ** base.tokenDecimals);
        }
        return _directPriceUsd(entry);
    }

    /// @inheritdoc IPriceOracle
    function valueUsd(address token, uint256 amount) public view returns (uint256) {
        if (amount == 0) return 0;
        Feed memory entry = feeds[token];
        if (entry.kind == FeedKind.NONE) revert InvalidFeed();
        return amount.fullMulDiv(priceUsd(token), 10 ** entry.tokenDecimals);
    }

    /// @inheritdoc IPriceOracle
    function quoteOut(address tokenIn, uint256 amountIn, address tokenOut)
        external
        view
        returns (uint256)
    {
        if (amountIn == 0) return 0;
        if (tokenIn == tokenOut) return amountIn;
        Feed memory outFeed = feeds[tokenOut];
        if (outFeed.kind == FeedKind.NONE) revert InvalidFeed();
        uint256 usd = valueUsd(tokenIn, amountIn);
        return usd.fullMulDiv(10 ** outFeed.tokenDecimals, priceUsd(tokenOut));
    }

    function _directPriceUsd(Feed memory entry) internal view returns (uint256) {
        if (entry.kind == FeedKind.FIXED_USD) return entry.fixedPriceWad;
        (, int256 answer,, uint256 updatedAt,) =
            IChainlinkAggregator(entry.aggregator).latestRoundData();
        if (answer <= 0) revert InvalidPrice();
        if (updatedAt == 0) revert StalePrice();
        if (block.timestamp > updatedAt + entry.maxAge) revert StalePrice();
        return uint256(answer) * (10 ** (18 - entry.feedDecimals));
    }
}
