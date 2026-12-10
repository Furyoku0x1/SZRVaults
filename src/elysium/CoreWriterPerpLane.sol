// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IPerpExecutionLane } from "../interfaces/IPerpExecutionLane.sol";
import { CoreWriterLib } from "./CoreWriterLib.sol";
import { HyperCorePrecompiles } from "./HyperCorePrecompiles.sol";

/// @notice Elysium / HyperCore `IPerpExecutionLane` adapter backed by `CoreWriter`
/// (`0x3333...3333`) and HyperCore read precompiles (`0x0800`/`0x0803`/`0x0806`/`0x0807`/`0x080f`).
/// @dev Encapsulates all HyperCore-specific precompile reads, tick/lot quantization, and shim-to-
/// native migration so `PerpRatchetStrategy` remains 100% chain-agnostic across all EVM networks.
contract CoreWriterPerpLane is IPerpExecutionLane, ReentrancyGuard {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    struct CoreLaneConfig {
        address coreWriter;
        address coreBridgeTarget;
        uint64 coreUsdcToken;
        /// First market, configured at construction with the two decimals below.
        uint32 perpAsset;
        uint8 perpPriceDecimals;
        uint8 perpSzDecimals;
        address curator;
        address positionTarget;
        address withdrawableTarget;
        address marginSummaryTarget;
        address markPxTarget;
        address oraclePxTarget;
    }

    struct AssetDecimals {
        bool configured;
        uint8 priceDecimals;
        uint8 szDecimals;
    }

    uint8 internal constant PERP_MAX_DECIMALS = 6;
    uint256 internal constant CORE_PRICE_SCALE = 1e8;
    uint256 internal constant CORE_SZ_SCALE = 1e8;

    address public immutable coreWriter;
    address public immutable coreBridgeTarget;
    uint64 public immutable coreUsdcToken;
    address public immutable deployer;

    address public strategy;
    address public curator;
    address public nominee;
    bool public nativeLocked;

    address public positionTarget;
    address public withdrawableTarget;
    address public marginSummaryTarget;
    address public markPxTarget;
    address public oraclePxTarget;
    mapping(uint32 asset => AssetDecimals) public assetDecimals;

    error ZeroAddress();
    error NotDeployer();
    error NotCurator();
    error AlreadyBound();
    error AlreadyNative();
    error NotStrategy();
    error ZeroAmount();
    error ZeroPrice();
    error InvalidParams();
    error AmountOverflow();
    error AssetNotConfigured(uint32 asset);
    error AssetAlreadyConfigured(uint32 asset);

    event StrategyBound(address indexed strategy);
    event CuratorNominated(address indexed next);
    event CuratorSet(address indexed next);
    event SwitchedToNative();
    event MarginDeposited(address indexed fundingToken, uint256 amount, uint64 usd6);
    event OrderSubmitted(
        bytes32 indexed intentId, uint32 asset, bool isBuy, uint64 sz, uint64 px
    );
    event MarginWithdrawRequested(uint64 usd6, address indexed recipient);
    event SpotMoved(uint64 usd6, bool toPerp);
    event AssetDecimalsSet(uint32 indexed asset, uint8 priceDecimals, uint8 szDecimals);

    constructor(CoreLaneConfig memory cfg) {
        if (cfg.coreBridgeTarget == address(0)) revert ZeroAddress();
        if (cfg.curator == address(0)) revert ZeroAddress();
        coreWriter = cfg.coreWriter == address(0) ? CoreWriterLib.CORE_WRITER : cfg.coreWriter;
        coreBridgeTarget = cfg.coreBridgeTarget;
        coreUsdcToken = cfg.coreUsdcToken;
        _setAssetDecimals(cfg.perpAsset, cfg.perpPriceDecimals, cfg.perpSzDecimals);
        curator = cfg.curator;
        deployer = msg.sender;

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

    modifier onlyStrategy() {
        if (msg.sender != strategy) revert NotStrategy();
        _;
    }

    modifier onlyCurator() {
        if (msg.sender != curator) revert NotCurator();
        _;
    }

    function bindStrategy(address strategy_) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (strategy != address(0)) revert AlreadyBound();
        if (strategy_ == address(0)) revert ZeroAddress();
        strategy = strategy_;
        emit StrategyBound(strategy_);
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

    /// @notice Configures per-asset HyperCore `(priceDecimals, szDecimals)` for multi-asset
    /// strategies trading heterogeneous markets (e.g. BTC + ETH + HYPE) through one lane.
    /// @dev Set once per asset: HyperCore never changes a market's decimals, and rescaling a
    /// live asset would move every limit price and size by a power of ten.
    function setAssetDecimals(uint32 asset, uint8 priceDec, uint8 szDec) external onlyCurator {
        _setAssetDecimals(asset, priceDec, szDec);
    }

    function _setAssetDecimals(uint32 asset, uint8 priceDec, uint8 szDec) internal {
        // The position precompile takes a uint16 perp index.
        if (asset > type(uint16).max) revert InvalidParams();
        if (szDec > PERP_MAX_DECIMALS) revert InvalidParams();
        if (priceDec + szDec != PERP_MAX_DECIMALS) revert InvalidParams();
        if (assetDecimals[asset].configured) revert AssetAlreadyConfigured(asset);
        assetDecimals[asset] =
            AssetDecimals({ configured: true, priceDecimals: priceDec, szDecimals: szDec });
        emit AssetDecimalsSet(asset, priceDec, szDec);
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

    function perpAccount() external view returns (address) {
        return address(this);
    }

    function marginState() external view returns (MarginState memory state) {
        HyperCorePrecompiles.AccountMarginSummary memory margin =
            HyperCorePrecompiles.accountMarginSummary(marginSummaryTarget, address(this));
        uint64 free = HyperCorePrecompiles.withdrawable(withdrawableTarget, address(this));
        state = MarginState({
            accountValueUsd6: margin.accountValue,
            ntlPosUsd6: margin.ntlPos,
            withdrawableUsd6: free
        });
    }

    function prices(uint32 asset) external view returns (PerpPrices memory px) {
        uint256 rawMark = HyperCorePrecompiles.markPx(markPxTarget, asset);
        uint256 rawOracle = HyperCorePrecompiles.oraclePx(oraclePxTarget, asset);
        if (rawMark == 0) revert ZeroPrice();
        if (rawOracle == 0) revert ZeroPrice();
        (uint8 pDec,) = _decimalsFor(asset);
        uint256 scale = 10 ** (18 - pDec);
        px = PerpPrices({ markPxWad: rawMark * scale, oraclePxWad: rawOracle * scale });
    }

    function livePosition(uint32 asset) external view returns (PerpPosition memory pos) {
        (uint8 pDec, uint8 sDec) = _decimalsFor(asset);
        HyperCorePrecompiles.Position memory raw =
            HyperCorePrecompiles.position(positionTarget, address(this), uint16(asset));
        uint64 ntlUsd6;
        if (raw.szi != 0) {
            uint256 rawMark = HyperCorePrecompiles.markPx(markPxTarget, asset);
            if (rawMark != 0) {
                uint256 absSz =
                    raw.szi > 0 ? uint256(int256(raw.szi)) : uint256(-int256(raw.szi));
                uint256 markWad = rawMark * (10 ** (18 - pDec));
                uint256 ntl = absSz.fullMulDiv(markWad, (10 ** sDec) * 1e12);
                ntlUsd6 = ntl > type(uint64).max ? type(uint64).max : uint64(ntl);
            } else {
                ntlUsd6 = raw.entryNtl;
            }
        }
        pos = PerpPosition({
            szi: raw.szi,
            entryNtl: raw.entryNtl,
            notionalUsd6: ntlUsd6,
            isolatedRawUsd: raw.isolatedRawUsd,
            leverage: raw.leverage,
            isIsolated: raw.isIsolated
        });
    }

    function quoteOrder(
        uint32 asset,
        uint256 notionalUsd6,
        bool isBuy,
        uint16 maxOrderPremiumBps
    ) external view returns (uint64 limitPx, uint64 sz) {
        uint256 rawMark = HyperCorePrecompiles.markPx(markPxTarget, asset);
        if (rawMark == 0) revert ZeroPrice();
        (uint8 pDec, uint8 sDec) = _decimalsFor(asset);
        uint256 markWad = rawMark * (10 ** (18 - pDec));
        uint256 limWad = isBuy
            ? markWad * (10_000 + maxOrderPremiumBps) / 10_000
            : markWad * (10_000 - maxOrderPremiumBps) / 10_000;
        uint256 rawLim = limWad.fullMulDiv(CORE_PRICE_SCALE, 1e18);
        uint256 notionalWad = notionalUsd6 * 1e12;
        uint256 rawSz = notionalWad.fullMulDiv(CORE_SZ_SCALE, markWad);
        // HyperCore silently drops orders breaking its tick/lot rules. Buys round price down and
        // sells round up so the premium cap is never exceeded.
        rawLim = CoreWriterLib.quantizePx(rawLim, sDec, PERP_MAX_DECIMALS, !isBuy);
        rawSz = CoreWriterLib.quantizeSz(rawSz, sDec);
        if (rawLim > type(uint64).max) revert AmountOverflow();
        if (rawSz > type(uint64).max) revert AmountOverflow();
        limitPx = uint64(rawLim);
        sz = uint64(rawSz);
    }

    function depositMargin(address fundingToken, uint256 amount, uint64 usd6)
        external
        nonReentrant
        onlyStrategy
    {
        if (fundingToken == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (usd6 == 0) revert ZeroAmount();
        fundingToken.safeTransferFrom(msg.sender, address(this), amount);
        fundingToken.safeTransfer(coreBridgeTarget, amount);
        CoreWriterLib.send(coreWriter, CoreWriterLib.encodeUsdClassTransfer(usd6, true));
        emit MarginDeposited(fundingToken, amount, usd6);
    }

    function submitOrder(PerpOrder calldata order)
        external
        nonReentrant
        onlyStrategy
        returns (bytes32 intentId)
    {
        if (order.sz == 0) revert ZeroAmount();
        _decimalsFor(order.asset);
        bytes memory action = CoreWriterLib.encodeLimitOrder(
            order.asset,
            order.isBuy,
            order.limitPx,
            order.sz,
            order.reduceOnly,
            CoreWriterLib.TIF_IOC,
            order.cloid
        );
        CoreWriterLib.send(coreWriter, action);
        intentId = keccak256(abi.encode(address(this), order.cloid, block.number));
        emit OrderSubmitted(intentId, order.asset, order.isBuy, order.sz, order.limitPx);
    }

    function withdrawMargin(uint64 usd6, address recipient) external nonReentrant onlyStrategy {
        if (usd6 == 0) revert ZeroAmount();
        if (recipient == address(0)) revert ZeroAddress();
        CoreWriterLib.send(coreWriter, CoreWriterLib.encodeUsdClassTransfer(usd6, false));
        uint64 spotWei = usd6 * 100;
        CoreWriterLib.send(
            coreWriter, CoreWriterLib.encodeSpotSend(coreBridgeTarget, coreUsdcToken, spotWei)
        );
        emit MarginWithdrawRequested(usd6, recipient);
    }

    function claimWithdrawn(address token, address recipient)
        external
        nonReentrant
        onlyStrategy
        returns (uint256 amount)
    {
        if (recipient == address(0)) revert ZeroAddress();
        amount = token.balanceOf(address(this));
        if (amount != 0) token.safeTransfer(recipient, amount);
    }

    function moveSpot(uint64 usd6, bool toPerp) external nonReentrant onlyStrategy {
        if (usd6 == 0) revert ZeroAmount();
        if (toPerp) {
            CoreWriterLib.send(coreWriter, CoreWriterLib.encodeUsdClassTransfer(usd6, true));
        } else {
            CoreWriterLib.send(
                coreWriter,
                CoreWriterLib.encodeSpotSend(coreBridgeTarget, coreUsdcToken, usd6 * 100)
            );
        }
        emit SpotMoved(usd6, toPerp);
    }

    function _decimalsFor(uint32 asset) internal view returns (uint8 pDec, uint8 sDec) {
        AssetDecimals memory d = assetDecimals[asset];
        if (!d.configured) revert AssetNotConfigured(asset);
        return (d.priceDecimals, d.szDecimals);
    }
}
