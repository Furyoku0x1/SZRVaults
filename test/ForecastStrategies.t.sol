// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import {
    IForecastButterfly,
    IForecastCommon,
    IForecastLongVol247,
    IForecastMarketHours
} from "../src/interfaces/IForecast.sol";
import { IForecastExecutionLane } from "../src/interfaces/IForecastExecutionLane.sol";
import { ISwapAdapter } from "../src/interfaces/ISwapAdapter.sol";
import { ForecastBaseLane } from "../src/options/ForecastBaseLane.sol";
import { ForecastMathLib } from "../src/options/ForecastMathLib.sol";
import { ChainlinkOracle } from "../src/oracles/ChainlinkOracle.sol";
import {
    ForecastMultiDirectionalStrategy
} from "../src/strategies/ForecastMultiDirectionalStrategy.sol";
import { ForecastMultiStrategy } from "../src/strategies/ForecastMultiStrategy.sol";
import { ForecastSingleStrategy } from "../src/strategies/ForecastSingleStrategy.sol";
import { IndexYieldVault } from "../src/vault/IndexYieldVault.sol";
import { IndexYieldVaultFactory } from "../src/vault/IndexYieldVaultFactory.sol";
import { MockERC20 } from "./mocks/MockERC20.sol";
import { StrategyWorld } from "./utils/StrategyWorld.sol";

interface IERC1271Mock {
    function isValidSignature(bytes32 digest, bytes calldata sig) external view returns (bytes4);
}

/// @notice High-fidelity mock Forecast Long Vol kernel enforcing exact 512-bit `_checkSize`,
/// FIFO `queue`/`collect`, nonces, 5-arg and 6-arg `close`, and ERC-1271 `sell()`.
contract MockForecastLongVolKernel {
    using SafeTransferLib for address;

    bytes4 internal constant ERC1271_MAGIC = 0x1626ba7e;
    uint256 public constant WAD = 1e18;
    uint256 public constant SCALE = 1e18;

    address public immutable usdc;
    string internal domainName;
    string internal domainVersion;

    uint64 public marketCount;
    mapping(uint64 => IForecastLongVol247.Market) internal markets;
    mapping(address => uint256) internal cash;
    mapping(uint64 => mapping(address => uint256)) internal inside;
    mapping(uint64 => uint256) public issued;
    mapping(uint64 => uint256) public paidIn;
    mapping(uint64 => mapping(uint256 => IForecastCommon.Receipt)) internal receipts;
    mapping(bytes32 => IForecastLongVol247.Position) internal positions;
    mapping(address => mapping(uint256 => bool)) public usedNonce;

    error Invalid();
    error Size();
    error Insufficient();
    error Unauthorized();
    error Slippage();
    error Stale();
    error Expired();

    constructor(address usdc_, string memory name_, string memory version_) {
        usdc = usdc_;
        domainName = name_;
        domainVersion = version_;
    }

    function addMarket(address source, bytes32 feed, uint64 alpha, uint32 lmax, uint32 delta)
        external
        returns (uint64 id)
    {
        id = ++marketCount;
        markets[id] = IForecastLongVol247.Market(source, alpha, lmax, feed, delta);
    }

    function market(uint64 id) external view returns (IForecastLongVol247.Market memory) {
        return markets[id];
    }

    function position(bytes32 id) external view returns (IForecastLongVol247.Position memory) {
        return positions[id];
    }

    function cashOf(address account) external view returns (uint256) {
        return cash[account];
    }

    function insideOf(uint64 marketId, address account) external view returns (uint256) {
        return inside[marketId][account];
    }

    function receipt(uint64 marketId, uint256 id)
        external
        view
        returns (IForecastCommon.Receipt memory)
    {
        return receipts[marketId][id];
    }

    function eip712Domain()
        external
        view
        returns (
            bytes1 fields,
            string memory name,
            string memory version,
            uint256 chainId,
            address verifyingContract,
            bytes32 salt,
            uint256[] memory extensions
        )
    {
        return (
            hex"0f",
            domainName,
            domainVersion,
            block.chainid,
            address(this),
            bytes32(0),
            new uint256[](0)
        );
    }

    function deposit(address account, uint256 amount) external {
        usdc.safeTransferFrom(msg.sender, address(this), amount);
        cash[account] += amount;
    }

    function open(
        IForecastLongVol247.Order calldata o,
        uint256 size,
        IForecastCommon.Signature calldata
    ) external returns (bytes32 id) {
        if (msg.sender != o.owner) revert Unauthorized();
        IForecastLongVol247.Market memory m = markets[o.market];
        if (m.source == address(0)) revert Invalid();
        _verifyLongSize(o.fee, o.lifetime, size, m.alpha, m.lmax);
        if (cash[o.owner] < o.fee) revert Insufficient();
        cash[o.owner] -= o.fee;
        paidIn[o.market] += o.fee;
        id = keccak256(abi.encode(o.owner, o.salt));
        positions[id] = IForecastLongVol247.Position({
            owner: o.owner,
            side: o.side,
            market: o.market,
            size: uint160(size),
            opened: uint32(block.timestamp),
            lifetime: o.lifetime,
            exit: 0
        });
    }

    function close(bytes32 id, uint256, uint256, uint256, IForecastCommon.Signature calldata)
        external
    {
        IForecastLongVol247.Position storage p = positions[id];
        if (msg.sender != p.owner) revert Unauthorized();
        p.exit = uint32(block.timestamp) + markets[p.market].delta;
    }

    function close(
        bytes32 id,
        uint256,
        uint256 replaces,
        uint256,
        uint256,
        IForecastCommon.Signature calldata
    ) external {
        IForecastLongVol247.Position storage p = positions[id];
        if (msg.sender != p.owner) revert Unauthorized();
        if (p.exit != replaces) revert Invalid();
        p.exit = uint32(block.timestamp) + markets[p.market].delta;
    }

    function mockSettle(bytes32 id, uint256 payoutInside) external {
        IForecastLongVol247.Position memory p = positions[id];
        if (p.owner == address(0)) revert Invalid();
        inside[p.market][p.owner] += payoutInside;
        delete positions[id];
    }

    function mockAddPaidIn(uint64 marketId, uint256 amount) external {
        usdc.safeTransferFrom(msg.sender, address(this), amount);
        paidIn[marketId] += amount;
    }

    function queue(uint64 marketId, uint256 face) external returns (uint256 id) {
        if (inside[marketId][msg.sender] < face) revert Insufficient();
        inside[marketId][msg.sender] -= face;
        id = issued[marketId];
        uint256 end = id + face;
        issued[marketId] = end;
        receipts[marketId][id] = IForecastCommon.Receipt(msg.sender, end, 0);
    }

    function available(uint64 marketId, uint256 id) public view returns (uint256) {
        IForecastCommon.Receipt storage r = receipts[marketId][id];
        uint256 paid = paidIn[marketId];
        uint256 top = r.end < paid ? r.end : paid;
        uint256 cursor = id + r.collected;
        return top > cursor ? top - cursor : 0;
    }

    function collect(uint64 marketId, uint256 id) external {
        IForecastCommon.Receipt storage r = receipts[marketId][id];
        if (msg.sender != r.owner) revert Unauthorized();
        uint256 amt = available(marketId, id);
        if (amt == 0) revert Insufficient();
        r.collected += amt;
        cash[msg.sender] += amt;
    }

    function sell(
        IForecastCommon.Sale calldata s,
        uint256 insideAmt,
        uint256 cashAmt,
        IForecastCommon.Signature calldata sig
    ) external {
        if (block.timestamp > s.deadline) revert Expired();
        if (usedNonce[s.account][s.nonce]) revert Stale();
        if (cashAmt * WAD < insideAmt * s.minPrice) revert Slippage();
        bytes32 digest = ForecastMathLib.sellDigest(
            address(this), s.account, s.market, msg.sender, s.minPrice, s.nonce, s.deadline
        );
        if (IERC1271Mock(s.account).isValidSignature(digest, sig.sig) != ERC1271_MAGIC) {
            revert Unauthorized();
        }
        if (inside[s.market][s.account] < insideAmt) revert Insufficient();
        if (cash[msg.sender] < cashAmt) revert Insufficient();
        inside[s.market][s.account] -= insideAmt;
        inside[s.market][msg.sender] += insideAmt;
        cash[msg.sender] -= cashAmt;
        cash[s.account] += cashAmt;
    }

    function revoke(
        address account,
        uint256 nonce,
        uint256,
        uint256,
        IForecastCommon.Signature calldata
    ) external {
        if (msg.sender != account) revert Unauthorized();
        usedNonce[account][nonce] = true;
    }

    function withdraw(
        address account,
        address to,
        uint256 amount,
        uint256 nonce,
        uint256,
        uint256,
        IForecastCommon.Signature calldata
    ) external {
        if (msg.sender != account) revert Unauthorized();
        if (usedNonce[account][nonce]) revert Stale();
        usedNonce[account][nonce] = true;
        if (cash[account] < amount) revert Insufficient();
        cash[account] -= amount;
        usdc.safeTransfer(to, amount);
    }

    function _verifyLongSize(
        uint256 fee,
        uint256 lifetime,
        uint256 size,
        uint256 alpha,
        uint256 lmax
    ) internal pure {
        if (lifetime == 0) revert Invalid();
        if (lifetime > lmax) revert Invalid();
        uint256 paid = fee * SCALE;
        if (size > paid) revert Size();
        uint256 at = size * alpha;
        uint256 next = (size + 1) * alpha;
        if (_below(paid, paid, at * lifetime, at)) revert Size();
        if (!_below(paid, paid, next * lifetime, next)) revert Size();
    }

    function _below(uint256 a, uint256 b, uint256 c, uint256 d) internal pure returns (bool) {
        (uint256 ah, uint256 al) = _prod(a, b);
        (uint256 ch, uint256 cl) = _prod(c, d);
        if (ah < ch) return true;
        if (ah > ch) return false;
        return al < cl;
    }

    function _prod(uint256 a, uint256 b) internal pure returns (uint256 h, uint256 l) {
        unchecked {
            l = a * b;
            uint256 mm = mulmod(a, b, type(uint256).max);
            h = mm - l - (mm < l ? 1 : 0);
        }
    }
}

/// @notice High-fidelity mock Forecast Short Vol (Butterfly) kernel enforcing exact 512-bit
/// `_checkOpen`, FIFO `queue`/`collect`, and ERC-1271 `sell()`.
contract MockForecastButterflyKernel {
    using SafeTransferLib for address;

    bytes4 internal constant ERC1271_MAGIC = 0x1626ba7e;
    uint256 public constant WAD = 1e18;
    uint256 public constant PI_NUM = 103_993;
    uint256 public constant PI_DEN = 33_102;

    address public immutable usdc;
    uint64 public marketCount;
    mapping(uint64 => IForecastButterfly.Market) internal markets;
    mapping(address => uint256) internal cash;
    mapping(uint64 => mapping(address => uint256)) internal inside;
    mapping(uint64 => uint256) public issued;
    mapping(uint64 => uint256) public paidIn;
    mapping(uint64 => mapping(uint256 => IForecastCommon.Receipt)) internal receipts;
    mapping(bytes32 => IForecastButterfly.Position) internal positions;
    mapping(address => mapping(uint256 => bool)) public usedNonce;

    error Invalid();
    error Size();
    error Band();
    error Insufficient();
    error Unauthorized();
    error Slippage();
    error Stale();
    error Expired();

    constructor(address usdc_) {
        usdc = usdc_;
    }

    function addMarket(
        address source,
        bytes32 feed,
        uint64 alpha,
        uint32 lmax,
        uint32 delta,
        uint32 lmin,
        uint64 bmin
    ) external returns (uint64 id) {
        id = ++marketCount;
        markets[id] = IForecastButterfly.Market(source, alpha, lmax, feed, delta, lmin, bmin);
    }

    function market(uint64 id) external view returns (IForecastButterfly.Market memory) {
        return markets[id];
    }

    function position(bytes32 id) external view returns (IForecastButterfly.Position memory) {
        return positions[id];
    }

    function cashOf(address account) external view returns (uint256) {
        return cash[account];
    }

    function insideOf(uint64 marketId, address account) external view returns (uint256) {
        return inside[marketId][account];
    }

    function eip712Domain()
        external
        view
        returns (
            bytes1,
            string memory,
            string memory,
            uint256,
            address,
            bytes32,
            uint256[] memory
        )
    {
        return (
            hex"0f",
            "Forecast short vol",
            "1",
            block.chainid,
            address(this),
            bytes32(0),
            new uint256[](0)
        );
    }

    function deposit(address account, uint256 amount) external {
        usdc.safeTransferFrom(msg.sender, address(this), amount);
        cash[account] += amount;
    }

    function open(
        IForecastButterfly.Order calldata o,
        uint256 win,
        IForecastCommon.Signature calldata
    ) external returns (bytes32 id) {
        if (msg.sender != o.owner) revert Unauthorized();
        IForecastButterfly.Market memory m = markets[o.market];
        if (m.source == address(0)) revert Invalid();
        _verifyOpen(o.fee, o.lifetime, o.band, win, m);
        if (cash[o.owner] < o.fee) revert Insufficient();
        cash[o.owner] -= o.fee;
        paidIn[o.market] += o.fee;
        id = keccak256(abi.encode(o.owner, o.salt));
        positions[id] = IForecastButterfly.Position({
            owner: o.owner,
            side: 0,
            market: o.market,
            size: uint160(win),
            opened: uint32(block.timestamp),
            lifetime: o.lifetime,
            exit: 0,
            band: o.band
        });
    }

    function mockSettle(bytes32 id, uint256 payoutInside) external {
        IForecastButterfly.Position memory p = positions[id];
        if (p.owner == address(0)) revert Invalid();
        inside[p.market][p.owner] += payoutInside;
        delete positions[id];
    }

    function queue(uint64 marketId, uint256 face) external returns (uint256 id) {
        if (inside[marketId][msg.sender] < face) revert Insufficient();
        inside[marketId][msg.sender] -= face;
        id = issued[marketId];
        uint256 end = id + face;
        issued[marketId] = end;
        receipts[marketId][id] = IForecastCommon.Receipt(msg.sender, end, 0);
    }

    function available(uint64 marketId, uint256 id) public view returns (uint256) {
        IForecastCommon.Receipt storage r = receipts[marketId][id];
        uint256 paid = paidIn[marketId];
        uint256 top = r.end < paid ? r.end : paid;
        uint256 cursor = id + r.collected;
        return top > cursor ? top - cursor : 0;
    }

    function collect(uint64 marketId, uint256 id) external {
        IForecastCommon.Receipt storage r = receipts[marketId][id];
        if (msg.sender != r.owner) revert Unauthorized();
        uint256 amt = available(marketId, id);
        if (amt == 0) revert Insufficient();
        r.collected += amt;
        cash[msg.sender] += amt;
    }

    function sell(
        IForecastCommon.Sale calldata s,
        uint256 insideAmt,
        uint256 cashAmt,
        IForecastCommon.Signature calldata sig
    ) external {
        if (block.timestamp > s.deadline) revert Expired();
        if (usedNonce[s.account][s.nonce]) revert Stale();
        if (cashAmt * WAD < insideAmt * s.minPrice) revert Slippage();
        bytes32 digest = ForecastMathLib.sellDigest(
            address(this), s.account, s.market, msg.sender, s.minPrice, s.nonce, s.deadline
        );
        if (IERC1271Mock(s.account).isValidSignature(digest, sig.sig) != ERC1271_MAGIC) {
            revert Unauthorized();
        }
        if (inside[s.market][s.account] < insideAmt) revert Insufficient();
        if (cash[msg.sender] < cashAmt) revert Insufficient();
        inside[s.market][s.account] -= insideAmt;
        inside[s.market][msg.sender] += insideAmt;
        cash[msg.sender] -= cashAmt;
        cash[s.account] += cashAmt;
    }

    function revoke(
        address account,
        uint256 nonce,
        uint256,
        uint256,
        IForecastCommon.Signature calldata
    ) external {
        if (msg.sender != account) revert Unauthorized();
        usedNonce[account][nonce] = true;
    }

    function withdraw(
        address account,
        address to,
        uint256 amount,
        uint256 nonce,
        uint256,
        uint256,
        IForecastCommon.Signature calldata
    ) external {
        if (msg.sender != account) revert Unauthorized();
        if (usedNonce[account][nonce]) revert Stale();
        usedNonce[account][nonce] = true;
        if (cash[account] < amount) revert Insufficient();
        cash[account] -= amount;
        usdc.safeTransfer(to, amount);
    }

    function _verifyOpen(
        uint256 fee,
        uint256 lifetime,
        uint256 band,
        uint256 win,
        IForecastButterfly.Market memory m
    ) internal pure {
        if (lifetime < m.lmin) revert Invalid();
        if (lifetime > m.lmax) revert Invalid();
        if (band < m.bmin) revert Band();
        if (win > type(uint128).max) revert Size();
        uint256 c = PI_DEN * band;
        uint256 a = c * win;
        uint256 b = 2 * PI_NUM * fee * m.alpha;
        uint256 bl = b * lifetime;
        if (_below(bl, b, a, a)) revert Size();
        if (!_below(bl, b, a + c, a + c)) revert Size();
    }

    function _below(uint256 a, uint256 b, uint256 c, uint256 d) internal pure returns (bool) {
        (uint256 ah, uint256 al) = _prod(a, b);
        (uint256 ch, uint256 cl) = _prod(c, d);
        if (ah < ch) return true;
        if (ah > ch) return false;
        return al < cl;
    }

    function _prod(uint256 a, uint256 b) internal pure returns (uint256 h, uint256 l) {
        unchecked {
            l = a * b;
            uint256 mm = mulmod(a, b, type(uint256).max);
            h = mm - l - (mm < l ? 1 : 0);
        }
    }
}

contract ForecastStrategiesTest is StrategyWorld {
    address internal constant CURATOR = address(0xC001);
    address internal constant KEEPER = address(0xBEEF);
    address internal constant FORECAST_VAULT = address(0xF00D);

    MockERC20 internal usdc;
    MockERC20 internal weth;
    uint256 internal poolId;
    ERC20 internal pool;
    IndexYieldVaultFactory internal vaultFactory;
    ChainlinkOracle internal oracle;

    MockForecastLongVolKernel internal k247;
    MockForecastLongVolKernel internal kMkt;
    MockForecastButterflyKernel internal kFly;

    function setUp() public virtual override {
        super.setUp();
        vm.warp(1_760_000_000);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);

        address[] memory toks = new address[](2);
        toks[0] = address(usdc);
        toks[1] = address(weth);
        uint256[] memory weights = new uint256[](2);
        weights[0] = 0.5e18;
        weights[1] = 0.5e18;
        uint256[] memory initBals = new uint256[](2);
        initBals[0] = 3_000_000e6;
        initBals[1] = 1_000e18;
        (poolId, pool) = _createCustomPool(toks, weights, initBals, 60_000e18, FEE);
        vaultFactory = new IndexYieldVaultFactory(pools);

        oracle = new ChainlinkOracle(address(this));
        oracle.setFixedFeed(address(usdc), 1e18);
        oracle.setFixedFeed(address(weth), 3_000e18);

        k247 = new MockForecastLongVolKernel(address(usdc), "Forecast", "5");
        kMkt = new MockForecastLongVolKernel(address(usdc), "Forecast market hours", "1");
        kFly = new MockForecastButterflyKernel(address(usdc));

        k247.addMarket(address(0x1111), bytes32("BTC"), 20_000_000_000_000, 86_400, 3);
        k247.addMarket(address(0x1111), bytes32("ETH"), 25_000_000_000_000, 86_400, 3);
        kMkt.addMarket(address(0x2222), bytes32("NVDA"), 30_000_000_000_000, 21_600, 3);
        kFly.addMarket(address(0x3333), bytes32("BTC"), 20_000_000_000_000, 86_400, 3, 60, 5e14);
        kFly.addMarket(address(0x3333), bytes32("ETH"), 25_000_000_000_000, 86_400, 3, 60, 5e14);
    }

    function _accrueForecastYield() internal {
        _accruePoolFees(poolId, 2, 1_500);
    }

    function testFuzz_forecastMathLibLongVolExact512Bit(
        uint96 fee,
        uint32 lifetime,
        uint64 alpha
    ) public pure {
        uint256 f = bound(fee, 1e6, 1_000_000e6);
        uint256 l = bound(lifetime, 1, 86_400);
        uint256 a = bound(alpha, 1e10, 1e16);
        uint256 sz = ForecastMathLib.computeLongVolSize(f, l, a);
        uint256 paid = f * 1e18;
        assertLe(sz, paid);
        // Verify exact 512-bit predicate: (sz*a)^2 * l <= paid^2 < ((sz+1)*a)^2 * l.
        uint256 at = sz * a;
        uint256 nxt = (sz + 1) * a;
        assertFalse(_lt512(paid, paid, at * l, at));
        assertTrue(_lt512(paid, paid, nxt * l, nxt));
    }

    function testFuzz_forecastMathLibButterflyExact512Bit(
        uint96 fee,
        uint32 lifetime,
        uint64 band,
        uint64 alpha
    ) public pure {
        uint256 f = bound(fee, 1e6, 100_000e6);
        uint256 l = bound(lifetime, 60, 86_400);
        uint256 a = bound(alpha, 1e11, 5e14);
        uint256 bnd = bound(band, 2 * a, 1e17);
        uint256 win = ForecastMathLib.computeButterflyWin(f, l, bnd, a);
        uint256 c = 33_102 * bnd;
        uint256 b = 2 * 103_993 * f * a;
        uint256 bl = b * l;
        assertFalse(_lt512(bl, b, c * win, c * win));
        assertTrue(_lt512(bl, b, c * (win + 1), c * (win + 1)));
    }

    function test_forecastSingleStrategyStraddleRollQueueCollectAndSweep() public {
        (ForecastBaseLane lane, ForecastSingleStrategy strat, IndexYieldVault vault) =
            _deploySingleStraddle();

        // Harvest real swap fees -> deposits USDC into Forecast 24/7 cash.
        _accrueForecastYield();
        uint256 usdcFee = _earnedToken(poolId, address(vault), address(usdc));
        vault.harvest("");
        uint256 budget0 = strat.budgetUsdc();
        assertGt(budget0, 1_000e6);
        assertEq(k247.cashOf(address(lane)), budget0);

        // Permissionless autonomous roll opens a Straddle (Long + Short legs).
        vm.prank(KEEPER);
        (bytes32 longId, bytes32 shortId, uint96 feePaid) = strat.roll();
        assertTrue(longId != bytes32(0));
        assertTrue(shortId != bytes32(0));
        assertEq(k247.position(longId).market, 1);
        assertEq(k247.position(shortId).market, 1);
        assertEq(strat.budgetUsdc(), budget0 - feePaid);

        // Winning long leg settles for 1,200 USDC of INSIDE; external market fees fund the line.
        k247.mockSettle(longId, 1_200e6);
        usdc.mint(address(this), 2_000e6);
        usdc.approve(address(k247), 2_000e6);
        k247.mockAddPaidIn(1, 2_000e6);

        // Permissionless queue -> collect -> skim (60% to vault, 40% compounded) -> sweep.
        assertEq(usdc.balanceOf(address(vault)), usdcFee);
        vm.startPrank(KEEPER);
        uint256 receiptId = strat.queueInside();
        uint256 collected = strat.collectReceipt(receiptId);
        assertEq(collected, 1_200e6);

        (uint256 toVault, uint256 compounded) = strat.skimProfits();
        assertEq(toVault, 720e6);
        assertEq(compounded, 480e6);

        (uint256 sent, uint256 keeperPaid) = strat.sweepProfits();
        vm.stopPrank();
        assertEq(keeperPaid, 7.2e6);
        assertEq(sent, 712.8e6);
        assertEq(usdc.balanceOf(address(vault)) - usdcFee, sent);
        assertEq(usdc.balanceOf(KEEPER), keeperPaid);
    }

    function _deploySingleStraddle()
        internal
        returns (ForecastBaseLane lane, ForecastSingleStrategy strat, IndexYieldVault vault)
    {
        lane = new ForecastBaseLane(address(usdc));
        strat = new ForecastSingleStrategy(
            ForecastSingleStrategy.SingleConfig({
                indexPool: address(pool),
                oracle: oracle,
                maxSlippageBps: 500,
                curator: CURATOR,
                lane: lane,
                market: IForecastExecutionLane.MarketRef({
                    kind: IForecastExecutionLane.KernelKind.LONG_VOL_247,
                    kernel: address(k247),
                    marketId: 1
                }),
                instrument: IForecastExecutionLane.Instrument.STRADDLE,
                rewardToken: address(usdc),
                spotSwapPool: address(0),
                spotSwapAdapter: ISwapAdapter(address(0)),
                swapRoute: "",
                lifetime: 3_600,
                band: 0,
                tradeFractionBps: 5_000,
                minTradeFeeUsdc: 10e6,
                maxTradeFeeUsdc: 5_000e6,
                profitSkimBps: 6_000,
                minSkimUsdc: 10e6,
                minSalePriceWad: 0.9e18,
                sweepBountyBps: 100,
                actionCooldown: 60
            })
        );
        lane.bindStrategy(address(strat));
        vault = _createAndSeedVault(address(strat), "Forecast Straddle", "svFC-STR");
    }

    function test_forecastMultiDirectionalButterflyWeightsAndErc1271Sale() public {
        (ForecastBaseLane lane, ForecastMultiDirectionalStrategy strat, IndexYieldVault vault) =
            _deployButterflyBasket();

        // Curator cannot exceed maxMarketWeightBps (75%).
        uint16[] memory badW = new uint16[](2);
        badW[0] = 8_000;
        badW[1] = 2_000;
        vm.prank(CURATOR);
        vm.expectRevert(ForecastMultiDirectionalStrategy.InvalidWeights.selector);
        strat.setTargetWeights(badW);

        // Curator updates weights to 70/30 within cap.
        uint16[] memory nextW = new uint16[](2);
        nextW[0] = 7_000;
        nextW[1] = 3_000;
        vm.prank(CURATOR);
        strat.setTargetWeights(nextW);

        _accrueForecastYield();
        vault.harvest("");

        // Permissionless rolls on both butterfly markets.
        vm.prank(KEEPER);
        (bytes32 btcFlyId,, uint96 btcFee) = strat.rollMarket(0);
        vm.prank(KEEPER);
        (bytes32 ethFlyId,, uint96 ethFee) = strat.rollMarket(1);
        assertGt(btcFee, ethFee);
        assertGt(kFly.position(btcFlyId).size, 0);
        assertGt(kFly.position(ethFlyId).size, 0);

        _executeAndVerifyButterflyErc1271Sale(lane, strat, vault, btcFlyId);
    }

    function _deployButterflyBasket()
        internal
        returns (
            ForecastBaseLane lane,
            ForecastMultiDirectionalStrategy strat,
            IndexYieldVault vault
        )
    {
        lane = new ForecastBaseLane(address(usdc));
        IForecastExecutionLane.MarketRef[] memory mkts =
            new IForecastExecutionLane.MarketRef[](2);
        mkts[0] = IForecastExecutionLane.MarketRef({
            kind: IForecastExecutionLane.KernelKind.SHORT_VOL_BUTTERFLY,
            kernel: address(kFly),
            marketId: 1
        });
        mkts[1] = IForecastExecutionLane.MarketRef({
            kind: IForecastExecutionLane.KernelKind.SHORT_VOL_BUTTERFLY,
            kernel: address(kFly),
            marketId: 2
        });
        uint16[] memory w = new uint16[](2);
        w[0] = 6_000;
        w[1] = 4_000;

        strat = new ForecastMultiDirectionalStrategy(
            ForecastMultiDirectionalStrategy.MultiDirectionalConfig({
                indexPool: address(pool),
                oracle: oracle,
                maxSlippageBps: 500,
                curator: CURATOR,
                lane: lane,
                instrument: IForecastExecutionLane.Instrument.BUTTERFLY,
                markets: mkts,
                targetWeightsBps: w,
                maxMarketWeightBps: 7_500,
                lifetime: 300,
                band: 1e15,
                rewardToken: address(usdc),
                spotSwapPool: address(0),
                spotSwapAdapter: ISwapAdapter(address(0)),
                swapRoute: "",
                tradeFractionBps: 5_000,
                minTradeFeeUsdc: 10e6,
                maxTradeFeeUsdc: 5_000e6,
                profitSkimBps: 10_000,
                minSkimUsdc: 10e6,
                minSalePriceWad: 0.9e18,
                sweepBountyBps: 50,
                actionCooldown: 30
            })
        );
        lane.bindStrategy(address(strat));
        vault = _createAndSeedVault(address(strat), "Forecast Fly", "svFC-FLY");
    }

    function _executeAndVerifyButterflyErc1271Sale(
        ForecastBaseLane lane,
        ForecastMultiDirectionalStrategy strat,
        IndexYieldVault vault,
        bytes32 btcFlyId
    ) internal {
        // BTC butterfly settles for 500 USDC of INSIDE -> sell instantly to Forecast Vault via
        // ERC-1271!
        kFly.mockSettle(btcFlyId, 500e6);
        usdc.mint(FORECAST_VAULT, 1_000e6);
        vm.startPrank(FORECAST_VAULT);
        usdc.approve(address(kFly), 1_000e6);
        kFly.deposit(FORECAST_VAULT, 1_000e6);
        vm.stopPrank();

        // Below immutable minSalePriceWad (0.90) reverts.
        vm.prank(CURATOR);
        vm.expectRevert(ForecastMultiDirectionalStrategy.PriceBelowFloor.selector);
        strat.approveInsideSale(0, FORECAST_VAULT, 0.89e18, block.timestamp + 1 hours);

        uint256 deadline = block.timestamp + 1 hours;
        vm.prank(CURATOR);
        (uint256 nonce, bytes32 digest) =
            strat.approveInsideSale(0, FORECAST_VAULT, 0.94e18, deadline);

        // Forecast Vault executes kernel.sell() with ERC-1271 proof from ForecastBaseLane.
        IForecastCommon.Sale memory sale = IForecastCommon.Sale({
            account: address(lane),
            market: 1,
            minPrice: 0.94e18,
            nonce: nonce,
            generation: 0,
            deadline: deadline
        });
        vm.prank(FORECAST_VAULT);
        kFly.sell(sale, 500e6, 475e6, IForecastCommon.Signature(address(lane), ""));
        assertEq(kFly.insideOf(1, address(lane)), 0);

        // Revoking sale prevents reuse.
        vm.prank(CURATOR);
        strat.revokeInsideSale(digest);
        (address saleKernel,) = lane.approvedSales(digest);
        assertEq(saleKernel, address(0));

        // Permissionless skim (100%) + sweep streams to vault.
        uint256 vaultUsdcBefore = usdc.balanceOf(address(vault));
        vm.startPrank(KEEPER);
        (uint256 toVault,) = strat.skimProfits(address(kFly));
        assertEq(toVault, 475e6);
        (uint256 sent,) = strat.sweepProfits();
        vm.stopPrank();
        assertGt(sent, 470e6);
        assertEq(usdc.balanceOf(address(vault)) - vaultUsdcBefore, sent);
    }

    function _createAndSeedVault(address strat, string memory name, string memory sym)
        internal
        returns (IndexYieldVault vault)
    {
        vault = IndexYieldVault(
            vaultFactory.createVault(
                IndexYieldVault.Config({
                    name: name,
                    symbol: sym,
                    indexPool: address(pool),
                    strategy: strat,
                    curator: CURATOR,
                    rewardPeriod: 1 days,
                    feeBps: 500,
                    keeperBountyBps: 50,
                    minHarvestShares: 0
                })
            )
        );
        ForecastSingleStrategy(strat).bindVault(address(vault));
        pool.transfer(CURATOR, 50_000e18);
        vm.startPrank(CURATOR);
        pool.approve(address(vault), 50_000e18);
        vault.seed(50_000e18, CURATOR);
        vm.stopPrank();
    }

    function _lt512(uint256 a, uint256 b, uint256 c, uint256 d) internal pure returns (bool) {
        (uint256 ah, uint256 al) = _mul512(a, b);
        (uint256 ch, uint256 cl) = _mul512(c, d);
        if (ah < ch) return true;
        if (ah > ch) return false;
        return al < cl;
    }

    function _mul512(uint256 a, uint256 b) internal pure returns (uint256 h, uint256 l) {
        unchecked {
            l = a * b;
            uint256 mm = mulmod(a, b, type(uint256).max);
            h = mm - l - (mm < l ? 1 : 0);
        }
    }
}

contract ForecastMultiStrategiesTest is StrategyWorld {
    address internal constant CURATOR = address(0xC001);
    address internal constant KEEPER = address(0xBEEF);
    address internal constant FORECAST_VAULT = address(0xF00D);

    MockERC20 internal usdc;
    MockERC20 internal weth;
    uint256 internal poolId;
    ERC20 internal pool;
    IndexYieldVaultFactory internal vaultFactory;
    ChainlinkOracle internal oracle;

    MockForecastLongVolKernel internal k247;
    MockForecastLongVolKernel internal kMkt;
    MockForecastButterflyKernel internal kFly;

    function setUp() public virtual override {
        super.setUp();
        vm.warp(1_760_000_000);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);

        address[] memory toks = new address[](2);
        toks[0] = address(usdc);
        toks[1] = address(weth);
        uint256[] memory weights = new uint256[](2);
        weights[0] = 0.5e18;
        weights[1] = 0.5e18;
        uint256[] memory initBals = new uint256[](2);
        initBals[0] = 3_000_000e6;
        initBals[1] = 1_000e18;
        (poolId, pool) = _createCustomPool(toks, weights, initBals, 60_000e18, FEE);
        vaultFactory = new IndexYieldVaultFactory(pools);

        oracle = new ChainlinkOracle(address(this));
        oracle.setFixedFeed(address(usdc), 1e18);
        oracle.setFixedFeed(address(weth), 3_000e18);

        k247 = new MockForecastLongVolKernel(address(usdc), "Forecast", "5");
        kMkt = new MockForecastLongVolKernel(address(usdc), "Forecast market hours", "1");
        kFly = new MockForecastButterflyKernel(address(usdc));

        k247.addMarket(address(0x1111), bytes32("BTC"), 20_000_000_000_000, 86_400, 3);
        k247.addMarket(address(0x1111), bytes32("ETH"), 25_000_000_000_000, 86_400, 3);
        kMkt.addMarket(address(0x2222), bytes32("NVDA"), 30_000_000_000_000, 21_600, 3);
        kFly.addMarket(address(0x3333), bytes32("BTC"), 20_000_000_000_000, 86_400, 3, 60, 5e14);
        kFly.addMarket(address(0x3333), bytes32("ETH"), 25_000_000_000_000, 86_400, 3, 60, 5e14);
    }

    function _accrueForecastYield() internal {
        _accruePoolFees(poolId, 2, 1_500);
    }

    function test_forecastMultiStrategyAllThreeKernelsGuardrailsAndReallocation() public {
        (ForecastMultiStrategy strat, IndexYieldVault vault) = _deployMultiStrategy();

        _accrueForecastYield();
        uint256 usdcFee = _earnedToken(poolId, address(vault), address(usdc));
        vault.harvest("");
        assertGt(strat.kernelBudget(address(k247)), 2_000e6);

        // Curator reallocates idle USDC from 24/7 kernel -> market-hours + butterfly kernels.
        vm.startPrank(CURATOR);
        strat.reallocateCash(address(k247), address(kMkt), 600e6);
        strat.reallocateCash(address(k247), address(kFly), 600e6);

        // Guardrail checks: lifetime out of bounds, narrow butterfly band, oversized fee revert.
        vm.expectRevert(ForecastMultiStrategy.LifetimeOutOfBounds.selector);
        strat.openPosition(0, IForecastExecutionLane.Instrument.LONG, 100e6, 30, 0);
        vm.expectRevert(ForecastMultiStrategy.BandTooNarrow.selector);
        strat.openPosition(2, IForecastExecutionLane.Instrument.BUTTERFLY, 100e6, 300, 5e14);
        vm.expectRevert(ForecastMultiStrategy.FeeOutOfBounds.selector);
        strat.openPosition(2, IForecastExecutionLane.Instrument.BUTTERFLY, 500e6, 300, 1e15);

        // 1. BTC Long on 24/7 kernel + 5-arg early close.
        (bytes32 btcLong,) =
            strat.openPosition(0, IForecastExecutionLane.Instrument.LONG, 200e6, 3_600, 0);
        strat.closePosition(0, btcLong, 0);
        assertGt(k247.position(btcLong).exit, 0);

        // 2. NVDA Short on Market-Hours kernel + 6-arg early close.
        vm.warp(vm.getBlockTimestamp() + 15);
        (bytes32 nvdaShort,) =
            strat.openPosition(1, IForecastExecutionLane.Instrument.SHORT, 200e6, 3_600, 0);
        strat.closePosition(1, nvdaShort, 0);
        assertGt(kMkt.position(nvdaShort).exit, 0);

        // 3. BTC Butterfly on Short Vol kernel.
        vm.warp(vm.getBlockTimestamp() + 15);
        (bytes32 btcFly,) = strat.openPosition(
            2, IForecastExecutionLane.Instrument.BUTTERFLY, 200e6, 600, 1.5e15
        );
        vm.stopPrank();
        assertGt(kFly.position(btcFly).size, 0);

        // Settle NVDA short -> permissionless queue/collect/skim/sweep works without curator.
        kMkt.mockSettle(nvdaShort, 400e6);
        usdc.mint(address(this), 1_000e6);
        usdc.approve(address(kMkt), 1_000e6);
        kMkt.mockAddPaidIn(1, 1_000e6);

        assertEq(usdc.balanceOf(address(vault)), usdcFee);
        vm.startPrank(KEEPER);
        uint256 rId = strat.queueInside(1);
        strat.collectReceipt(1, rId);
        (uint256 toVault, uint256 comp) = strat.skimProfits(address(kMkt));
        assertEq(toVault, 200e6);
        assertEq(comp, 200e6);
        (uint256 sent,) = strat.sweepProfits();
        vm.stopPrank();
        assertEq(sent, 198e6);
        assertEq(usdc.balanceOf(address(vault)) - usdcFee, 198e6);
    }

    function _deployMultiStrategy()
        internal
        returns (ForecastMultiStrategy strat, IndexYieldVault vault)
    {
        ForecastBaseLane lane = new ForecastBaseLane(address(usdc));
        IForecastExecutionLane.MarketRef[] memory mkts =
            new IForecastExecutionLane.MarketRef[](3);
        mkts[0] = IForecastExecutionLane.MarketRef({
            kind: IForecastExecutionLane.KernelKind.LONG_VOL_247,
            kernel: address(k247),
            marketId: 1
        });
        mkts[1] = IForecastExecutionLane.MarketRef({
            kind: IForecastExecutionLane.KernelKind.LONG_VOL_MARKET_HOURS,
            kernel: address(kMkt),
            marketId: 1
        });
        mkts[2] = IForecastExecutionLane.MarketRef({
            kind: IForecastExecutionLane.KernelKind.SHORT_VOL_BUTTERFLY,
            kernel: address(kFly),
            marketId: 1
        });

        strat = new ForecastMultiStrategy(
            ForecastMultiStrategy.MultiConfig({
                indexPool: address(pool),
                oracle: oracle,
                maxSlippageBps: 500,
                curator: CURATOR,
                lane: lane,
                markets: mkts,
                rewardToken: address(usdc),
                spotSwapPool: address(0),
                spotSwapAdapter: ISwapAdapter(address(0)),
                swapRoute: "",
                minLifetime: 60,
                maxLifetime: 7_200,
                minBandWad: 1e15,
                maxTradeBps: 4_000,
                minTradeFeeUsdc: 10e6,
                maxTradeFeeUsdc: 2_000e6,
                profitSkimBps: 5_000,
                minSkimUsdc: 10e6,
                minSalePriceWad: 0.9e18,
                sweepBountyBps: 100,
                actionCooldown: 10
            })
        );
        lane.bindStrategy(address(strat));
        vault = _seedMultiVault(strat);
    }

    function _seedMultiVault(ForecastMultiStrategy strat)
        internal
        returns (IndexYieldVault vault)
    {
        vault = IndexYieldVault(
            vaultFactory.createVault(
                IndexYieldVault.Config({
                    name: "Forecast All",
                    symbol: "svFC-ALL",
                    indexPool: address(pool),
                    strategy: address(strat),
                    curator: CURATOR,
                    rewardPeriod: 1 days,
                    feeBps: 500,
                    keeperBountyBps: 50,
                    minHarvestShares: 0
                })
            )
        );
        strat.bindVault(address(vault));
        pool.transfer(CURATOR, 50_000e18);
        vm.startPrank(CURATOR);
        pool.approve(address(vault), 50_000e18);
        vault.seed(50_000e18, CURATOR);
        vm.stopPrank();
    }
}
