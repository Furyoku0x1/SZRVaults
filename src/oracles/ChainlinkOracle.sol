// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IHyperCoreOracle } from "../interfaces/IHyperCoreOracle.sol";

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

/// @notice Chainlink-backed USD oracle implementing `IHyperCoreOracle` so all `SZRVaults`
/// strategies work identically on Robinhood Chain (Borro Markets stock tokens + USDG) and other
/// EVM chains without HyperCore precompiles.
contract ChainlinkOracle is IHyperCoreOracle {
    using FixedPointMathLib for uint256;

    struct Feed {
        bool configured;
        bool isFixed;
        address aggregator;
        uint8 tokenDecimals;
        uint8 feedDecimals;
        uint64 maxAge;
        uint256 fixedPriceWad;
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

    event AdminNominated(address indexed next);
    event AdminSet(address indexed next);
    event FeedSet(address indexed token, address indexed aggregator, uint64 maxAge);
    event FixedFeedSet(address indexed token, uint256 fixedPriceWad);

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
            configured: true,
            isFixed: false,
            aggregator: aggregator,
            tokenDecimals: tokenDec,
            feedDecimals: feedDec,
            maxAge: maxAge,
            fixedPriceWad: 0
        });
        emit FeedSet(token, aggregator, maxAge);
    }

    function setFixedFeed(address token, uint256 fixedPriceWad) external onlyAdmin {
        if (token == address(0)) revert ZeroAddress();
        if (fixedPriceWad == 0) revert InvalidPrice();
        uint8 tokenDec = IChainlinkToken(token).decimals();
        if (tokenDec > 18) revert InvalidDecimals();
        feeds[token] = Feed({
            configured: true,
            isFixed: true,
            aggregator: address(0),
            tokenDecimals: tokenDec,
            feedDecimals: 18,
            maxAge: 0,
            fixedPriceWad: fixedPriceWad
        });
        emit FixedFeedSet(token, fixedPriceWad);
    }

    function feedOf(address token) external view returns (Feed memory) {
        return feeds[token];
    }

    /// @inheritdoc IHyperCoreOracle
    function priceUsd(address token) public view returns (uint256) {
        Feed memory entry = feeds[token];
        if (!entry.configured) revert InvalidFeed();
        if (entry.isFixed) return entry.fixedPriceWad;
        (, int256 answer,, uint256 updatedAt,) =
            IChainlinkAggregator(entry.aggregator).latestRoundData();
        if (answer <= 0) revert InvalidPrice();
        if (updatedAt == 0) revert StalePrice();
        if (block.timestamp > updatedAt + entry.maxAge) revert StalePrice();
        return uint256(answer) * (10 ** (18 - entry.feedDecimals));
    }

    /// @inheritdoc IHyperCoreOracle
    function valueUsd(address token, uint256 amount) public view returns (uint256) {
        if (amount == 0) return 0;
        Feed memory entry = feeds[token];
        if (!entry.configured) revert InvalidFeed();
        return amount.fullMulDiv(priceUsd(token), 10 ** entry.tokenDecimals);
    }

    /// @inheritdoc IHyperCoreOracle
    function quoteOut(address tokenIn, uint256 amountIn, address tokenOut)
        external
        view
        returns (uint256)
    {
        if (amountIn == 0) return 0;
        if (tokenIn == tokenOut) return amountIn;
        Feed memory outFeed = feeds[tokenOut];
        if (!outFeed.configured) revert InvalidFeed();
        uint256 usd = valueUsd(tokenIn, amountIn);
        return usd.fullMulDiv(10 ** outFeed.tokenDecimals, priceUsd(tokenOut));
    }
}
