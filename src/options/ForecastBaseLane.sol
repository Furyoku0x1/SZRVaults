// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import {
    IForecastButterfly,
    IForecastCommon,
    IForecastLongVol247,
    IForecastMarketHours
} from "../interfaces/IForecast.sol";
import { IForecastExecutionLane } from "../interfaces/IForecastExecutionLane.sol";
import { ForecastMathLib } from "./ForecastMathLib.sol";

/// @notice 1-to-1 strategy-bound Forecast Protocol execution lane for Base (and any EVM chain
/// deploying Forecast kernels).
/// @dev Unifies all three Forecast kernels (24/7 crypto Long Vol, market-hours equities Long Vol,
/// and Short Vol Butterfly), computes exact 512-bit sizing on-chain, implements ERC-1271 strictly
/// for strategy-approved `INSIDE` sales (never withdrawals or trades), and allows cash withdrawals
/// only back to the bound `strategy`.
contract ForecastBaseLane is IForecastExecutionLane, ReentrancyGuard {
    using SafeTransferLib for address;

    bytes4 internal constant ERC1271_MAGIC = 0x1626ba7e;
    bytes4 internal constant ERC1271_INVALID = 0xffffffff;

    address public immutable usdc;
    address public immutable deployer;

    struct SaleApproval {
        address kernel;
        uint256 nonce;
    }

    /// Forecast keeps one unordered nonce bitmap per account for `revoke` and `withdraw`.
    /// Withdrawals count up from here and sales from 1, so revoking a sale can never burn a
    /// nonce a withdrawal will need.
    uint256 internal constant WITHDRAW_NONCE_BASE = 1 << 255;
    /// Longest a standing sale approval may run before the curator must renew it.
    uint256 public constant MAX_SALE_WINDOW = 7 days;

    address public strategy;
    uint256 public nextSalt;
    uint256 public nextNonce;
    uint256 public nextWithdrawNonce;
    /// Live sale approvals by digest; `kernel == 0` means not approved.
    mapping(bytes32 digest => SaleApproval) public approvedSales;

    error ZeroAddress();
    error NotDeployer();
    error AlreadyBound();
    error NotStrategy();
    error InvalidMarket();
    error InvalidInstrument();
    error InvalidAmount();
    error InvalidRecipient();
    error CloseNotSupported();
    error InvalidDeadline();
    error UnknownSale();

    event StrategyBound(address indexed strategy);
    event CashDeposited(address indexed kernel, uint256 amount);
    event CashWithdrawn(address indexed kernel, uint256 amount, address indexed to);
    event PositionOpened(
        address indexed kernel,
        uint64 indexed marketId,
        Instrument instrument,
        bytes32 primaryId,
        bytes32 secondaryId,
        uint96 fee,
        uint32 lifetime,
        uint64 band
    );
    event PositionClosed(address indexed kernel, bytes32 indexed positionId, uint256 keep);
    event InsideQueued(
        address indexed kernel, uint64 indexed marketId, uint256 face, uint256 id
    );
    event ReceiptCollected(
        address indexed kernel, uint64 indexed marketId, uint256 indexed id, uint256 collected
    );
    event InsideSaleApproved(
        address indexed kernel,
        uint64 indexed marketId,
        address indexed buyer,
        uint256 minPriceWad,
        uint256 nonce,
        uint256 deadline,
        bytes32 digest
    );
    event InsideSaleRevoked(address indexed kernel, uint256 nonce, bytes32 digest);

    constructor(address usdc_) {
        if (usdc_ == address(0)) revert ZeroAddress();
        usdc = usdc_;
        deployer = msg.sender;
    }

    modifier onlyStrategy() {
        if (msg.sender != strategy) revert NotStrategy();
        _;
    }

    /// @notice One-time immutable binding to the owning Forecast strategy.
    function bindStrategy(address strategy_) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (strategy != address(0)) revert AlreadyBound();
        if (strategy_ == address(0)) revert ZeroAddress();
        strategy = strategy_;
        emit StrategyBound(strategy_);
    }

    /// @notice ERC-1271 signature check used exclusively by Forecast's `sell()` for explicitly
    /// approved `SELL_TYPEHASH` digests. Never approves withdrawals, opens, closes, or keys.
    function isValidSignature(bytes32 digest, bytes calldata) external view returns (bytes4) {
        if (approvedSales[digest].kernel != address(0)) return ERC1271_MAGIC;
        return ERC1271_INVALID;
    }

    function cashOf(address kernel) external view returns (uint256) {
        return IForecastCommon(kernel).cashOf(address(this));
    }

    function insideOf(address kernel, uint64 marketId) external view returns (uint256) {
        return IForecastCommon(kernel).insideOf(marketId, address(this));
    }

    function availableReceipt(address kernel, uint64 marketId, uint256 receiptId)
        external
        view
        returns (uint256)
    {
        return IForecastCommon(kernel).available(marketId, receiptId);
    }

    function validateMarket(MarketRef calldata m) external view returns (bool) {
        if (m.kernel == address(0)) return false;
        if (m.marketId == 0) return false;
        if (IForecastCommon(m.kernel).usdc() != usdc) return false;
        if (m.kind == KernelKind.SHORT_VOL_BUTTERFLY) {
            IForecastButterfly.Market memory bm =
                IForecastButterfly(m.kernel).market(m.marketId);
            return bm.source != address(0);
        }
        IForecastLongVol247.Market memory lm = IForecastLongVol247(m.kernel).market(m.marketId);
        return lm.source != address(0);
    }

    /// @dev Long Vol kernels cap the lifetime; the Butterfly kernel also sets a minimum lifetime
    /// and a minimum band. A ticket outside them can never be opened.
    function validateTicket(MarketRef calldata m, uint32 lifetime, uint64 band)
        external
        view
        returns (bool)
    {
        if (lifetime == 0) return false;
        if (m.kind == KernelKind.SHORT_VOL_BUTTERFLY) {
            IForecastButterfly.Market memory bm =
                IForecastButterfly(m.kernel).market(m.marketId);
            if (lifetime < bm.lmin) return false;
            if (band < bm.bmin) return false;
            return lifetime <= bm.lmax;
        }
        return lifetime <= IForecastLongVol247(m.kernel).market(m.marketId).lmax;
    }

    function depositCash(address kernel, uint256 amount) external nonReentrant onlyStrategy {
        if (kernel == address(0)) revert ZeroAddress();
        if (amount == 0) revert InvalidAmount();
        if (IForecastCommon(kernel).usdc() != usdc) revert InvalidMarket();
        usdc.safeTransferFrom(msg.sender, address(this), amount);
        usdc.safeApproveWithRetry(kernel, amount);
        IForecastCommon(kernel).deposit(address(this), amount);
        usdc.safeApprove(kernel, 0);
        emit CashDeposited(kernel, amount);
    }

    function openPosition(
        MarketRef calldata m,
        Instrument instrument,
        uint96 fee,
        uint32 lifetime,
        uint64 band
    ) external nonReentrant onlyStrategy returns (bytes32 primaryId, bytes32 secondaryId) {
        if (fee == 0) revert InvalidAmount();
        if (m.kind == KernelKind.SHORT_VOL_BUTTERFLY) {
            if (instrument != Instrument.BUTTERFLY) revert InvalidInstrument();
            primaryId = _openButterfly(m.kernel, m.marketId, fee, lifetime, band);
        } else {
            if (instrument == Instrument.BUTTERFLY) revert InvalidInstrument();
            if (instrument == Instrument.STRADDLE) {
                (primaryId, secondaryId) = _openStraddle(m.kernel, m.marketId, fee, lifetime);
            } else {
                IForecastLongVol247.Side side = instrument == Instrument.LONG
                    ? IForecastLongVol247.Side.Long
                    : IForecastLongVol247.Side.Short;
                primaryId = _openLongVolLeg(m.kernel, m.marketId, side, fee, lifetime);
            }
        }
        emit PositionOpened(
            m.kernel, m.marketId, instrument, primaryId, secondaryId, fee, lifetime, band
        );
    }

    function closePosition(MarketRef calldata m, bytes32 positionId, uint256 keep)
        external
        nonReentrant
        onlyStrategy
    {
        if (m.kind == KernelKind.SHORT_VOL_BUTTERFLY) revert CloseNotSupported();
        IForecastCommon.Signature memory emptySig =
            IForecastCommon.Signature({ signer: address(this), sig: "" });
        if (m.kind == KernelKind.LONG_VOL_247) {
            IForecastLongVol247(m.kernel).close(positionId, keep, 0, block.timestamp, emptySig);
        } else {
            IForecastLongVol247.Position memory pos =
                IForecastMarketHours(m.kernel).position(positionId);
            IForecastMarketHours(m.kernel)
                .close(positionId, keep, pos.exit, 0, block.timestamp, emptySig);
        }
        emit PositionClosed(m.kernel, positionId, keep);
    }

    function queueInside(address kernel, uint64 marketId, uint256 face)
        external
        nonReentrant
        onlyStrategy
        returns (uint256 receiptId)
    {
        if (face == 0) revert InvalidAmount();
        receiptId = IForecastCommon(kernel).queue(marketId, face);
        emit InsideQueued(kernel, marketId, face, receiptId);
    }

    function collectReceipt(address kernel, uint64 marketId, uint256 receiptId)
        external
        nonReentrant
        onlyStrategy
        returns (uint256 collected)
    {
        uint256 beforeCash = IForecastCommon(kernel).cashOf(address(this));
        IForecastCommon(kernel).collect(marketId, receiptId);
        uint256 afterCash = IForecastCommon(kernel).cashOf(address(this));
        collected = afterCash - beforeCash;
        emit ReceiptCollected(kernel, marketId, receiptId, collected);
    }

    function approveInsideSale(
        address kernel,
        uint64 marketId,
        address buyer,
        uint256 minPriceWad,
        uint256 deadline
    ) external nonReentrant onlyStrategy returns (uint256 nonce, bytes32 digest) {
        if (kernel == address(0)) revert ZeroAddress();
        if (buyer == address(0)) revert ZeroAddress();
        // `sell` does not consume the nonce, so an approval stays fillable until it expires.
        if (deadline < block.timestamp) revert InvalidDeadline();
        if (deadline > block.timestamp + MAX_SALE_WINDOW) revert InvalidDeadline();
        nonce = ++nextNonce;
        digest = ForecastMathLib.sellDigest(
            kernel, address(this), marketId, buyer, minPriceWad, nonce, deadline
        );
        approvedSales[digest] = SaleApproval({ kernel: kernel, nonce: nonce });
        emit InsideSaleApproved(kernel, marketId, buyer, minPriceWad, nonce, deadline, digest);
    }

    /// @dev Takes only the digest: the kernel and nonce come from the approval itself, so a
    /// wrong or hostile nonce can never be burnt.
    function revokeInsideSale(bytes32 digest)
        external
        nonReentrant
        onlyStrategy
        returns (uint256 nonce)
    {
        SaleApproval memory sale = approvedSales[digest];
        if (sale.kernel == address(0)) revert UnknownSale();
        nonce = sale.nonce;
        delete approvedSales[digest];
        IForecastCommon.Signature memory emptySig =
            IForecastCommon.Signature({ signer: address(this), sig: "" });
        IForecastCommon(sale.kernel).revoke(address(this), nonce, 0, block.timestamp, emptySig);
        emit InsideSaleRevoked(sale.kernel, nonce, digest);
    }

    /// @notice Withdraws USDC from Forecast `cashOf` strictly back to `strategy`.
    function withdrawCash(address kernel, uint256 amount, address to)
        external
        nonReentrant
        onlyStrategy
    {
        if (amount == 0) revert InvalidAmount();
        if (to != strategy) revert InvalidRecipient();
        uint256 nonce = WITHDRAW_NONCE_BASE + ++nextWithdrawNonce;
        IForecastCommon.Signature memory emptySig =
            IForecastCommon.Signature({ signer: address(this), sig: "" });
        IForecastCommon(kernel)
            .withdraw(address(this), to, amount, nonce, 0, block.timestamp, emptySig);
        emit CashWithdrawn(kernel, amount, to);
    }

    function _openStraddle(address kernel, uint64 marketId, uint96 fee, uint32 lifetime)
        internal
        returns (bytes32 longId, bytes32 shortId)
    {
        // Matches Forecast docs: odd cent goes to the Long leg.
        uint96 shortFee = fee / 2;
        uint96 longFee = fee - shortFee;
        if (shortFee == 0) revert InvalidAmount();
        longId =
            _openLongVolLeg(kernel, marketId, IForecastLongVol247.Side.Long, longFee, lifetime);
        shortId = _openLongVolLeg(
            kernel, marketId, IForecastLongVol247.Side.Short, shortFee, lifetime
        );
    }

    function _openLongVolLeg(
        address kernel,
        uint64 marketId,
        IForecastLongVol247.Side side,
        uint96 fee,
        uint32 lifetime
    ) internal returns (bytes32 id) {
        IForecastLongVol247.Market memory m = IForecastLongVol247(kernel).market(marketId);
        if (m.source == address(0)) revert InvalidMarket();
        uint256 sz = ForecastMathLib.computeLongVolSize(fee, lifetime, m.alpha);
        bytes32 salt = bytes32(++nextSalt);
        IForecastLongVol247.Order memory o = IForecastLongVol247.Order({
            owner: address(this),
            market: marketId,
            salt: salt,
            side: side,
            fee: fee,
            lifetime: lifetime,
            generation: 0,
            deadline: block.timestamp
        });
        IForecastCommon.Signature memory emptySig =
            IForecastCommon.Signature({ signer: address(this), sig: "" });
        id = IForecastLongVol247(kernel).open(o, sz, emptySig);
    }

    function _openButterfly(
        address kernel,
        uint64 marketId,
        uint96 fee,
        uint32 lifetime,
        uint64 band
    ) internal returns (bytes32 id) {
        IForecastButterfly.Market memory m = IForecastButterfly(kernel).market(marketId);
        if (m.source == address(0)) revert InvalidMarket();
        uint256 win = ForecastMathLib.computeButterflyWin(fee, lifetime, band, m.alpha);
        bytes32 salt = bytes32(++nextSalt);
        IForecastButterfly.Order memory o = IForecastButterfly.Order({
            owner: address(this),
            market: marketId,
            salt: salt,
            band: band,
            fee: fee,
            lifetime: lifetime,
            generation: 0,
            deadline: block.timestamp
        });
        IForecastCommon.Signature memory emptySig =
            IForecastCommon.Signature({ signer: address(this), sig: "" });
        id = IForecastButterfly(kernel).open(o, win, emptySig);
    }
}
