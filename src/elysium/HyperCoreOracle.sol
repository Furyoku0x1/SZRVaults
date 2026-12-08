// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IHyperCoreOracle } from "../interfaces/IHyperCoreOracle.sol";
import { HyperCorePrecompiles } from "./HyperCorePrecompiles.sol";

interface IOracleToken {
    function decimals() external view returns (uint8);
}

/// @notice USD price oracle backed by Elysium / HyperCore read precompiles (`0x0806`..`0x080e`).
/// @dev Supports configurable shim addresses (e.g. Protos / soft precompiles on Elysium before
/// native ArbOS upgrades) with a one-way `switchToNative()` migration to canonical addresses.
contract HyperCoreOracle is IHyperCoreOracle {
    using FixedPointMathLib for uint256;

    enum FeedKind {
        NONE,
        FIXED_USD,
        SPOT_PX,
        ORACLE_PX,
        MARK_PX,
        BBO_MID
    }

    struct Feed {
        FeedKind kind;
        uint32 assetIndex;
        uint8 tokenDecimals;
        uint8 priceDecimals;
        uint16 maxSpreadBps;
        uint256 fixedPriceWad;
    }

    uint256 public constant MAX_SPREAD_BPS = 2_000;

    address public admin;
    address public nominee;
    bool public nativeLocked;

    address public markPxTarget;
    address public oraclePxTarget;
    address public spotPxTarget;
    address public bboTarget;

    mapping(address token => Feed) internal feeds;

    error NotAdmin();
    error ZeroAddress();
    error InvalidFeed();
    error InvalidDecimals();
    error InvalidSpread();
    error ZeroPrice();
    error CrossedBook();
    error SpreadTooWide();
    error AlreadyNative();

    event AdminNominated(address indexed next);
    event AdminSet(address indexed next);
    event FeedSet(
        address indexed token,
        FeedKind kind,
        uint32 assetIndex,
        uint8 tokenDecimals,
        uint8 priceDecimals
    );
    event TargetsUpdated(address markPx, address oraclePx, address spotPx, address bbo);
    event SwitchedToNative();

    constructor(
        address admin_,
        address markPxTarget_,
        address oraclePxTarget_,
        address spotPxTarget_,
        address bboTarget_
    ) {
        if (admin_ == address(0)) revert ZeroAddress();
        admin = admin_;
        markPxTarget =
            markPxTarget_ == address(0) ? HyperCorePrecompiles.MARK_PX : markPxTarget_;
        oraclePxTarget =
            oraclePxTarget_ == address(0) ? HyperCorePrecompiles.ORACLE_PX : oraclePxTarget_;
        spotPxTarget =
            spotPxTarget_ == address(0) ? HyperCorePrecompiles.SPOT_PX : spotPxTarget_;
        bboTarget = bboTarget_ == address(0) ? HyperCorePrecompiles.BBO : bboTarget_;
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

    /// @notice Updates shim precompile targets while not yet locked to native precompiles.
    function setPrecompileTargets(
        address markPxTarget_,
        address oraclePxTarget_,
        address spotPxTarget_,
        address bboTarget_
    ) external onlyAdmin {
        if (nativeLocked) revert AlreadyNative();
        if (markPxTarget_ == address(0)) revert ZeroAddress();
        if (oraclePxTarget_ == address(0)) revert ZeroAddress();
        if (spotPxTarget_ == address(0)) revert ZeroAddress();
        if (bboTarget_ == address(0)) revert ZeroAddress();
        markPxTarget = markPxTarget_;
        oraclePxTarget = oraclePxTarget_;
        spotPxTarget = spotPxTarget_;
        bboTarget = bboTarget_;
        emit TargetsUpdated(markPxTarget_, oraclePxTarget_, spotPxTarget_, bboTarget_);
    }

    /// @notice One-way switch locking all reads to canonical HyperCore precompile addresses.
    function switchToNative() external onlyAdmin {
        if (nativeLocked) revert AlreadyNative();
        nativeLocked = true;
        markPxTarget = HyperCorePrecompiles.MARK_PX;
        oraclePxTarget = HyperCorePrecompiles.ORACLE_PX;
        spotPxTarget = HyperCorePrecompiles.SPOT_PX;
        bboTarget = HyperCorePrecompiles.BBO;
        emit SwitchedToNative();
    }

    /// @notice Configures a HyperCore read-precompile price feed for `token`.
    /// @param priceDecimals Exponent `d` such that `rawPrice / 10^d` is the USD price per 1 token.
    /// Perps use `6 - szDecimals`; spot pairs use `8 - szDecimals`.
    function setFeed(
        address token,
        FeedKind kind,
        uint32 assetIndex,
        uint8 priceDecimals,
        uint16 maxSpreadBps
    ) external onlyAdmin {
        if (token == address(0)) revert ZeroAddress();
        if (kind == FeedKind.NONE) revert InvalidFeed();
        if (kind == FeedKind.FIXED_USD) revert InvalidFeed();
        if (priceDecimals > 18) revert InvalidDecimals();
        if (maxSpreadBps > MAX_SPREAD_BPS) revert InvalidSpread();
        uint8 tokenDecimals = IOracleToken(token).decimals();
        if (tokenDecimals > 18) revert InvalidDecimals();
        feeds[token] = Feed({
            kind: kind,
            assetIndex: assetIndex,
            tokenDecimals: tokenDecimals,
            priceDecimals: priceDecimals,
            maxSpreadBps: maxSpreadBps,
            fixedPriceWad: 0
        });
        emit FeedSet(token, kind, assetIndex, tokenDecimals, priceDecimals);
    }

    /// @notice Configures a fixed USD price feed (e.g. `1e18` for USDC).
    function setFixedFeed(address token, uint256 fixedPriceWad) external onlyAdmin {
        if (token == address(0)) revert ZeroAddress();
        if (fixedPriceWad == 0) revert ZeroPrice();
        uint8 tokenDecimals = IOracleToken(token).decimals();
        if (tokenDecimals > 18) revert InvalidDecimals();
        feeds[token] = Feed({
            kind: FeedKind.FIXED_USD,
            assetIndex: 0,
            tokenDecimals: tokenDecimals,
            priceDecimals: 18,
            maxSpreadBps: 0,
            fixedPriceWad: fixedPriceWad
        });
        emit FeedSet(token, FeedKind.FIXED_USD, 0, tokenDecimals, 18);
    }

    function feedOf(address token) external view returns (Feed memory) {
        return feeds[token];
    }

    /// @inheritdoc IHyperCoreOracle
    function priceUsd(address token) public view returns (uint256) {
        Feed memory entry = feeds[token];
        if (entry.kind == FeedKind.NONE) revert InvalidFeed();
        if (entry.kind == FeedKind.FIXED_USD) return entry.fixedPriceWad;
        uint256 raw = _readRaw(entry);
        if (raw == 0) revert ZeroPrice();
        return raw * (10 ** (18 - entry.priceDecimals));
    }

    /// @inheritdoc IHyperCoreOracle
    function valueUsd(address token, uint256 amount) public view returns (uint256) {
        if (amount == 0) return 0;
        Feed memory entry = feeds[token];
        if (entry.kind == FeedKind.NONE) revert InvalidFeed();
        uint256 px = priceUsd(token);
        return amount.fullMulDiv(px, 10 ** entry.tokenDecimals);
    }

    /// @inheritdoc IHyperCoreOracle
    function quoteOut(address tokenIn, uint256 amountIn, address tokenOut)
        external
        view
        returns (uint256)
    {
        if (amountIn == 0) return 0;
        if (tokenIn == tokenOut) return amountIn;
        uint256 usd = valueUsd(tokenIn, amountIn);
        Feed memory outFeed = feeds[tokenOut];
        if (outFeed.kind == FeedKind.NONE) revert InvalidFeed();
        uint256 outPx = priceUsd(tokenOut);
        return usd.fullMulDiv(10 ** outFeed.tokenDecimals, outPx);
    }

    function _readRaw(Feed memory entry) internal view returns (uint256) {
        if (entry.kind == FeedKind.SPOT_PX) {
            return HyperCorePrecompiles.spotPx(spotPxTarget, entry.assetIndex);
        }
        if (entry.kind == FeedKind.ORACLE_PX) {
            return HyperCorePrecompiles.oraclePx(oraclePxTarget, entry.assetIndex);
        }
        if (entry.kind == FeedKind.MARK_PX) {
            return HyperCorePrecompiles.markPx(markPxTarget, entry.assetIndex);
        }
        HyperCorePrecompiles.Bbo memory book =
            HyperCorePrecompiles.bbo(bboTarget, entry.assetIndex);
        if (book.bid == 0) revert ZeroPrice();
        if (book.ask == 0) revert ZeroPrice();
        if (book.bid > book.ask) revert CrossedBook();
        uint256 spread = uint256(book.ask - book.bid);
        if (entry.maxSpreadBps != 0) {
            if (spread * 10_000 > uint256(book.ask) * entry.maxSpreadBps) {
                revert SpreadTooWide();
            }
        }
        return (uint256(book.bid) + uint256(book.ask)) / 2;
    }
}
