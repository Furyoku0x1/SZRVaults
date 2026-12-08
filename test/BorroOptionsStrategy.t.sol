// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IBorroOptionsDesk } from "../src/interfaces/IBorroOptionsDesk.sol";
import { IMorphoVault } from "../src/interfaces/IMorpho.sol";
import { ChainlinkOracle } from "../src/oracles/ChainlinkOracle.sol";
import { BorroOptionsStrategy } from "../src/strategies/BorroOptionsStrategy.sol";
import { IndexYieldVault } from "../src/vault/IndexYieldVault.sol";
import { IndexYieldVaultFactory } from "../src/vault/IndexYieldVaultFactory.sol";
import { MockERC20 } from "./mocks/MockERC20.sol";
import { MockIndexPool, MockIndexPoolFactory } from "./mocks/MockIndexPool.sol";
import { MockChainlinkAggregator, MockMorphoVault } from "./mocks/MockMorpho.sol";

interface IERC1155Receiver {
    function onERC1155Received(address, address, uint256, uint256, bytes calldata)
        external
        returns (bytes4);
}

/// @notice Faithful mock of Borro's `OptionsDesk.sol` (ERC-1155 calls/puts order book).
contract MockOptionsDesk is IBorroOptionsDesk {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    struct StockInfo {
        address stockFeed;
        address vault;
        bool allowed;
    }

    uint256 internal constant UNIT = 1e18;

    address public immutable usdg;
    address public immutable usdgVault;
    uint256 public nextId = 1;

    mapping(address feed => StockInfo) internal stockMap;
    mapping(uint256 orderId => Order) internal orders;
    mapping(bytes32 seriesId => Series) internal seriesMap;
    mapping(address account => mapping(uint256 id => uint256)) public balanceOf;

    constructor(address usdg_, address usdgVault_) {
        usdg = usdg_;
        usdgVault = usdgVault_;
    }

    function setStock(address feed, address vault, bool allowed) external {
        stockMap[feed] = StockInfo(feed, vault, allowed);
    }

    function stocks(address feed) external view returns (address, address, bool) {
        StockInfo storage s = stockMap[feed];
        return (s.stockFeed, s.vault, s.allowed);
    }

    function orderOf(uint256 id) external view returns (Order memory) {
        return orders[id];
    }

    function seriesOf(bytes32 id) external view returns (Series memory) {
        return seriesMap[id];
    }

    function seriesIdOf(address feed, uint64 expiry, uint128 strike, bool isCall)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(feed, expiry, strike, isCall));
    }

    function expiryAfter(uint64 t) external pure returns (uint64) {
        return t + 7 days;
    }

    function postAsk(
        address feed,
        uint64 expiry,
        uint128 strike,
        bool isCall,
        uint128 units,
        uint128 premium,
        uint128 lockedShares
    ) external returns (uint256 orderId) {
        bytes32 sid = _ensureSeries(feed, expiry, strike, isCall);
        address colVault = isCall ? stockMap[feed].vault : usdgVault;
        colVault.safeTransferFrom(msg.sender, address(this), lockedShares);
        orderId = nextId++;
        orders[orderId] = Order(msg.sender, sid, true, units, premium, lockedShares, 0);
    }

    function fillAsk(uint256 orderId, uint128 units, uint128 maxPremium) external {
        Order storage o = orders[orderId];
        uint256 prem = uint256(units).fullMulDiv(o.premium, UNIT);
        if (prem > maxPremium) revert("too much");
        usdg.safeTransferFrom(msg.sender, o.maker, prem);
        o.units -= units;
        balanceOf[msg.sender][uint256(o.series)] += units;
        bytes4 magic = IERC1155Receiver(msg.sender)
            .onERC1155Received(msg.sender, address(0), uint256(o.series), units, "");
        if (magic != 0xf23a6e61) revert("bad erc1155");
    }

    function postBid(
        address feed,
        uint64 expiry,
        uint128 strike,
        bool isCall,
        uint128 units,
        uint128 premium
    ) external returns (uint256 orderId) {
        bytes32 sid = _ensureSeries(feed, expiry, strike, isCall);
        uint256 locked = uint256(units).fullMulDiv(premium, UNIT);
        usdg.safeTransferFrom(msg.sender, address(this), locked);
        orderId = nextId++;
        orders[orderId] = Order(msg.sender, sid, false, units, premium, uint128(locked), 0);
    }

    function cancel(uint256 orderId) external {
        Order memory o = orders[orderId];
        delete orders[orderId];
        if (!o.isAsk) {
            if (o.locked != 0) usdg.safeTransfer(o.maker, o.locked);
        }
    }

    function settleWithPayout(bytes32 sid, uint128 payoutSharesPerUnit) external {
        Series storage sr = seriesMap[sid];
        sr.settled = true;
        sr.payoutSharesPerUnit = payoutSharesPerUnit;
    }

    function settle(bytes32 sid, uint80) external {
        seriesMap[sid].settled = true;
    }

    function claim(bytes32 id, uint256 units, bool asShares) external returns (uint256 paid) {
        Series storage sr = seriesMap[id];
        if (!sr.settled) revert("not settled");
        balanceOf[msg.sender][uint256(id)] -= units;
        uint256 shares = units.fullMulDiv(sr.payoutSharesPerUnit, UNIT);
        if (shares == 0) return 0;
        if (sr.isCall) {
            stockMap[sr.feed].vault.safeTransfer(msg.sender, shares);
            return shares;
        }
        if (asShares) {
            usdgVault.safeTransfer(msg.sender, shares);
            return shares;
        }
        return IMorphoVault(usdgVault).redeem(shares, msg.sender, address(this));
    }

    function _ensureSeries(address feed, uint64 expiry, uint128 strike, bool isCall)
        internal
        returns (bytes32 sid)
    {
        sid = seriesIdOf(feed, expiry, strike, isCall);
        if (seriesMap[sid].feed == address(0)) {
            seriesMap[sid].feed = feed;
            seriesMap[sid].expiry = expiry;
            seriesMap[sid].strike = strike;
            seriesMap[sid].isCall = isCall;
        }
    }
}

contract BorroOptionsStrategyTest is Test {
    MockERC20 internal usdg;
    MockERC20 internal spy;
    MockMorphoVault internal steakUsdg;
    MockMorphoVault internal bSpy;
    MockChainlinkAggregator internal spyFeed;
    ChainlinkOracle internal oracle;
    MockOptionsDesk internal desk;

    MockIndexPool internal pool;
    MockIndexPoolFactory internal poolFactory;
    IndexYieldVaultFactory internal vaultFactory;

    address internal curator = address(0xC0FFEE);
    address internal alice = address(0xA11CE);
    address internal writer = address(0x5E11);
    address internal keeper = address(0xBEEF);

    function setUp() public {
        usdg = new MockERC20("USDG", "USDG", 6);
        spy = new MockERC20("SPY", "SPY", 18);
        steakUsdg = new MockMorphoVault(address(usdg), "Steakhouse USDG", "steakUSDG");
        bSpy = new MockMorphoVault(address(spy), "Borro SPY", "bSPY");
        spyFeed = new MockChainlinkAggregator(8, 600e8); // $600 SPY

        oracle = new ChainlinkOracle(curator);
        vm.startPrank(curator);
        oracle.setFixedFeed(address(usdg), 1e18);
        oracle.setFeed(address(spy), address(spyFeed), 24 hours);
        vm.stopPrank();

        desk = new MockOptionsDesk(address(usdg), address(steakUsdg));
        desk.setStock(address(spyFeed), address(bSpy), true);

        address[] memory toks = new address[](2);
        toks[0] = address(usdg);
        toks[1] = address(spy);
        uint256[] memory wts = new uint256[](2);
        wts[0] = 0.5e18;
        wts[1] = 0.5e18;
        uint256[] memory bals = new uint256[](2);
        bals[0] = 3_000_000e6;
        bals[1] = 5_000e18;

        pool = new MockIndexPool(toks, wts, bals, 1_000_000e18, 3e15);
        usdg.mint(address(pool), bals[0]);
        spy.mint(address(pool), bals[1]);
        pool.setRefPrice(address(usdg), 1e18);
        pool.setRefPrice(address(spy), 600e18);

        poolFactory = new MockIndexPoolFactory();
        poolFactory.registerPool(address(pool), true);
        vaultFactory = new IndexYieldVaultFactory(poolFactory);

        pool.transfer(curator, 20_000e18);
        pool.transfer(alice, 100_000e18);
    }

    function test_weeklyCallsStrategyFillsAskAndStreamsBspyPayout() public {
        // Calls: 2%–15% OTM ($612..$690), max 5% premium ($30/unit)
        (BorroOptionsStrategy strat, IndexYieldVault v) =
            _deployOptionsVault(true, false, 10_200, 11_500, 500);

        // Writer posts a 7-day $630 Call ask for 200 SPY units at $15 USDG/unit
        uint64 expiry = uint64(block.timestamp + 7 days);
        uint256 orderId = _postCallAsk(expiry, 630e8, 200e18, 15e6);

        // Harvest 10% index growth (~$5,454 USDG); the curator then buys 200 call units ($3,000)
        pool.setGrowthIndex(1.1e18);
        vm.prank(keeper);
        v.harvest("");
        vm.prank(curator);
        strat.buyAsk(orderId, 200e18);

        bytes32 sid = desk.seriesIdOf(address(spyFeed), expiry, 630e8, true);
        assertEq(desk.balanceOf(address(strat), uint256(sid)), 200e18);
        assertGt(strat.optionBudgetUsdg(), 2_400e6);

        // Expiry: SPY pumps ITM -> payout 0.05 bSPY shares per unit (10 bSPY total!)
        uint256 bSpyUnits = bSpy.previewDeposit(10e18);
        spy.mint(address(this), 10e18);
        spy.approve(address(bSpy), 10e18);
        bSpy.deposit(10e18, address(desk));
        desk.settleWithPayout(sid, uint128(bSpyUnits / 200));

        vm.prank(keeper);
        (uint256 rewardSent, uint256 keeperPaid) = strat.claimPayout(sid, 0);
        assertGt(rewardSent, 0);
        assertGt(keeperPaid, 0);
        assertEq(desk.balanceOf(address(strat), uint256(sid)), 0);

        // Alice streams and claims real interest-bearing bSPY shares!
        vm.warp(block.timestamp + 1 days);
        vm.prank(alice);
        uint256 aliceBspy = v.claim();
        assertGt(aliceBspy, 0);
        assertEq(bSpy.balanceOf(alice), aliceBspy);
    }

    function test_weeklyPutsCrashInsurancePaysCashUsdgToDepositors() public {
        // Protective puts: 5%–15% OTM ($510..$570), max 5% premium, cash USDG payout
        (BorroOptionsStrategy strat, IndexYieldVault v) =
            _deployOptionsVault(false, false, 8_500, 9_500, 500);

        uint64 expiry = uint64(block.timestamp + 7 days);
        uint256 orderId = _postPutAsk(expiry, 550e8, 100e18, 10e6);

        pool.setGrowthIndex(1.1e18);
        vm.prank(keeper);
        v.harvest("");

        // A keeper cannot spend the budget; the curator picks the ask
        vm.prank(keeper);
        vm.expectRevert(BorroOptionsStrategy.NotCurator.selector);
        strat.buyAsk(orderId, 100e18);
        vm.prank(curator);
        strat.buyAsk(orderId, 100e18);

        bytes32 sid = desk.seriesIdOf(address(spyFeed), expiry, 550e8, false);
        assertEq(desk.balanceOf(address(strat), uint256(sid)), 100e18);

        // Crash! Put expires ITM paying $50/unit ($5,000 USDG total)
        usdg.mint(address(this), 5_000e6);
        usdg.approve(address(steakUsdg), 5_000e6);
        uint256 shares = steakUsdg.deposit(5_000e6, address(desk));
        desk.settleWithPayout(sid, uint128(shares / 100));

        vm.prank(keeper);
        (uint256 usdgSent,) = strat.claimPayout(sid, 0);
        assertApproxEqRel(usdgSent, 4_950e6, 2e16);

        vm.warp(block.timestamp + 1 days);
        vm.prank(alice);
        uint256 aliceUsdg = v.claim();
        assertGt(aliceUsdg, 4_400e6);
    }

    function test_guardrailsRejectOverpricedOutOfBoundsAndWrongSideAsks() public {
        (BorroOptionsStrategy strat, IndexYieldVault v) =
            _deployOptionsVault(true, false, 10_200, 11_500, 500);

        pool.setGrowthIndex(1.1e18);
        v.harvest("");

        uint64 expiry = uint64(block.timestamp + 7 days);
        // 1. Overpriced ask: $40/unit (> 5% of $600 = $30)
        uint256 priceyId = _postCallAsk(expiry, 630e8, 10e18, 40e6);
        vm.expectRevert(BorroOptionsStrategy.PremiumTooHigh.selector);
        vm.prank(curator);
        strat.buyAsk(priceyId, 10e18);

        // 2. Strike out of bounds: $750 (> 115% of $600 = $690)
        uint256 badStrikeId = _postCallAsk(expiry, 750e8, 10e18, 10e6);
        vm.expectRevert(BorroOptionsStrategy.StrikeOutOfBounds.selector);
        vm.prank(curator);
        strat.buyAsk(badStrikeId, 10e18);

        // 3. Expiry too soon (< 1 day buffer)
        uint256 soonId = _postCallAsk(uint64(block.timestamp + 1 hours), 630e8, 10e18, 10e6);
        vm.expectRevert(BorroOptionsStrategy.ExpiryOutOfBounds.selector);
        vm.prank(curator);
        strat.buyAsk(soonId, 10e18);

        // 4. Wrong option side (put on a call vault)
        uint256 putId = _postPutAsk(expiry, 630e8, 10e18, 10e6);
        vm.expectRevert(BorroOptionsStrategy.InvalidOrder.selector);
        vm.prank(curator);
        strat.buyAsk(putId, 10e18);
    }

    function test_curatorPostBidAndPermissionlessExpiredCancelRecoversUsdg() public {
        (BorroOptionsStrategy strat, IndexYieldVault v) =
            _deployOptionsVault(true, false, 10_200, 11_500, 500);

        pool.setGrowthIndex(1.1e18);
        v.harvest("");
        uint256 budgetBefore = strat.optionBudgetUsdg();

        uint64 expiry = uint64(block.timestamp + 7 days);
        vm.prank(curator);
        uint256 bidId = strat.postOptionBid(expiry, 630e8, 100e18, 10e6);
        assertEq(strat.optionBudgetUsdg(), budgetBefore - 1_000e6);

        // Stranger cannot cancel before expiry
        vm.prank(keeper);
        vm.expectRevert(BorroOptionsStrategy.BidNotExpired.selector);
        strat.cancelBid(bidId);

        // After expiry, anyone can cancel and recover full $1,000 USDG back into optionBudgetUsdg
        vm.warp(expiry + 1);
        vm.prank(keeper);
        uint256 returned = strat.cancelBid(bidId);
        assertEq(returned, 1_000e6);
        assertEq(strat.optionBudgetUsdg(), budgetBefore);
    }

    function _deployOptionsVault(
        bool isCall,
        bool payoutAsShares,
        uint32 minStrikeBps,
        uint32 maxStrikeBps,
        uint16 maxPremiumBps
    ) internal returns (BorroOptionsStrategy strat, IndexYieldVault v) {
        BorroOptionsStrategy.OptionsConfig memory cfg =
            BorroOptionsStrategy.OptionsConfig({
                indexPool: address(pool),
                oracle: oracle,
                maxSlippageBps: 100,
                curator: curator,
                optionsDesk: desk,
                stockFeed: address(spyFeed),
                feedMaxAge: 24 hours,
                isCall: isCall,
                payoutAsShares: payoutAsShares,
                minExpiryBuffer: 1 days,
                maxExpiryHorizon: 14 days,
                minStrikeBps: minStrikeBps,
                maxStrikeBps: maxStrikeBps,
                maxPremiumBps: maxPremiumBps,
                claimBountyBps: 100
            });
        strat = new BorroOptionsStrategy(cfg);

        IndexYieldVault.Config memory vCfg = IndexYieldVault.Config({
            name: "Borro Options Vault",
            symbol: "boIDX",
            indexPool: address(pool),
            strategy: address(strat),
            curator: curator,
            rewardPeriod: 1 days,
            feeBps: 0,
            keeperBountyBps: 0,
            minHarvestShares: 1e14
        });
        v = IndexYieldVault(vaultFactory.createVault(vCfg));
        strat.bindVault(address(v));

        vm.startPrank(curator);
        pool.approve(address(v), 1_000e18);
        v.seed(1_000e18, curator);
        vm.stopPrank();

        vm.startPrank(alice);
        pool.approve(address(v), 9_000e18);
        v.deposit(9_000e18, alice);
        vm.stopPrank();
    }

    function _postCallAsk(uint64 expiry, uint128 strike, uint128 units, uint128 prem)
        internal
        returns (uint256)
    {
        spy.mint(writer, units);
        vm.startPrank(writer);
        spy.approve(address(bSpy), units);
        uint256 locked = bSpy.deposit(units, writer);
        bSpy.approve(address(desk), locked);
        uint256 id =
            desk.postAsk(address(spyFeed), expiry, strike, true, units, prem, uint128(locked));
        vm.stopPrank();
        return id;
    }

    function _postPutAsk(uint64 expiry, uint128 strike, uint128 units, uint128 prem)
        internal
        returns (uint256)
    {
        uint256 colUsdg = uint256(units) * uint256(strike) / 1e20;
        usdg.mint(writer, colUsdg);
        vm.startPrank(writer);
        usdg.approve(address(steakUsdg), colUsdg);
        uint256 locked = steakUsdg.deposit(colUsdg, writer);
        steakUsdg.approve(address(desk), locked);
        uint256 id =
            desk.postAsk(address(spyFeed), expiry, strike, false, units, prem, uint128(locked));
        vm.stopPrank();
        return id;
    }
}
