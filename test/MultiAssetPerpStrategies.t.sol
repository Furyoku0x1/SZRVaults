// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import {
    IPerpExecutionCallback,
    IPerpExecutionLane
} from "../src/interfaces/IPerpExecutionLane.sol";
import { ISwapAdapter } from "../src/interfaces/ISwapAdapter.sol";
import { ChainlinkOracle } from "../src/oracles/ChainlinkOracle.sol";
import {
    MultiAssetDirectionalPerpStrategy
} from "../src/strategies/MultiAssetDirectionalPerpStrategy.sol";
import {
    MultiAssetLongShortPerpStrategy
} from "../src/strategies/MultiAssetLongShortPerpStrategy.sol";
import { IndexYieldVault } from "../src/vault/IndexYieldVault.sol";
import { IndexYieldVaultFactory } from "../src/vault/IndexYieldVaultFactory.sol";
import { MockERC20 } from "./mocks/MockERC20.sol";
import { StrategyWorld } from "./utils/StrategyWorld.sol";

/// @notice Stateful chain-agnostic mock `IPerpExecutionLane` supporting multiple assets and both
/// Long & Short positions with zero HyperCore precompiles.
contract MockMultiAssetLane is IPerpExecutionLane {
    using SafeTransferLib for address;

    struct LoggedOrder {
        uint32 asset;
        bool isBuy;
        uint64 limitPx;
        uint64 sz;
        bool reduceOnly;
        uint128 cloid;
    }

    int64 public equityUsd6;
    uint64 public totalNtlUsd6;
    uint64 public freeUsd6;
    uint64 public lastWithdrawnUsd6;

    mapping(uint32 => uint256) public markWad;
    mapping(uint32 => uint256) public oracleWad;
    mapping(uint32 => PerpPosition) internal posMap;
    LoggedOrder[] public orders;

    function setPrices(uint32 asset, uint256 mark, uint256 orac) external {
        markWad[asset] = mark;
        oracleWad[asset] = orac;
    }

    function setMargin(int64 eq, uint64 ntl, uint64 free) external {
        equityUsd6 = eq;
        totalNtlUsd6 = ntl;
        freeUsd6 = free;
    }

    function setPosition(uint32 asset, int64 szi, uint64 ntlUsd6) external {
        posMap[asset] = PerpPosition({
            szi: szi,
            entryNtl: ntlUsd6,
            notionalUsd6: ntlUsd6,
            isolatedRawUsd: 0,
            leverage: 3,
            isIsolated: true
        });
    }

    function orderCount() external view returns (uint256) {
        return orders.length;
    }

    function orderAt(uint256 idx) external view returns (LoggedOrder memory) {
        return orders[idx];
    }

    function perpAccount() external view returns (address) {
        return address(this);
    }

    function marginState() external view returns (MarginState memory) {
        return MarginState({
            accountValueUsd6: equityUsd6, ntlPosUsd6: totalNtlUsd6, withdrawableUsd6: freeUsd6
        });
    }

    function prices(uint32 asset) external view returns (PerpPrices memory) {
        return PerpPrices({ markPxWad: markWad[asset], oraclePxWad: oracleWad[asset] });
    }

    function livePosition(uint32 asset) external view returns (PerpPosition memory) {
        return posMap[asset];
    }

    function quoteOrder(uint32 asset, uint256 notionalUsd6, bool isBuy, uint16 maxPremBps)
        external
        view
        returns (uint64 limitPx, uint64 sz)
    {
        uint256 m = markWad[asset];
        uint256 lim =
            isBuy ? m * (10_000 + maxPremBps) / 10_000 : m * (10_000 - maxPremBps) / 10_000;
        limitPx = uint64(lim / 1e10);
        sz = uint64((notionalUsd6 * 1e20) / m);
    }

    function depositMargin(address fundingToken, uint256 amount, uint64 usd6) external {
        fundingToken.safeTransferFrom(msg.sender, address(this), amount);
        equityUsd6 += int64(usd6);
        freeUsd6 += usd6;
    }

    function submitOrder(PerpOrder calldata order) external returns (bytes32) {
        orders.push(
            LoggedOrder({
                asset: order.asset,
                isBuy: order.isBuy,
                limitPx: order.limitPx,
                sz: order.sz,
                reduceOnly: order.reduceOnly,
                cloid: order.cloid
            })
        );
        return keccak256(abi.encode(order.asset, order.cloid, orders.length));
    }

    function withdrawMargin(uint64 usd6, address) external {
        lastWithdrawnUsd6 = usd6;
        if (freeUsd6 >= usd6) freeUsd6 -= usd6;
        if (equityUsd6 >= int64(usd6)) equityUsd6 -= int64(usd6);
    }

    function claimWithdrawn(address token, address recipient) external returns (uint256 amt) {
        amt = token.balanceOf(address(this));
        if (amt != 0) token.safeTransfer(recipient, amt);
    }

    function moveSpot(uint64, bool) external { }
}

contract MultiAssetPerpStrategiesTest is StrategyWorld {
    uint32 internal constant BTC = 0;
    uint32 internal constant ETH = 1;
    uint32 internal constant HYPE = 2;
    uint32 internal constant UNLISTED = 99;

    MockERC20 internal usdc;
    MockERC20 internal weth;
    ChainlinkOracle internal oracle;
    uint256 internal poolId;
    ERC20 internal pool;
    IndexYieldVaultFactory internal vaultFactory;

    address internal curator = address(0xC0FFEE);
    address internal alice = address(0xA11CE);
    address internal keeper = address(0xBEEF);

    function setUp() public virtual override {
        super.setUp();
        usdc = new MockERC20("USDC", "USDC", 6);
        weth = new MockERC20("WETH", "WETH", 18);

        oracle = new ChainlinkOracle(curator);
        vm.startPrank(curator);
        oracle.setFixedFeed(address(usdc), 1e18);
        oracle.setFixedFeed(address(weth), 3_000e18);
        vm.stopPrank();

        address[] memory toks = new address[](2);
        toks[0] = address(usdc);
        toks[1] = address(weth);
        uint256[] memory wts = new uint256[](2);
        wts[0] = 0.5e18;
        wts[1] = 0.5e18;
        uint256[] memory bals = new uint256[](2);
        bals[0] = 3_000_000e6;
        bals[1] = 1_000e18;
        (poolId, pool) = _createCustomPool(toks, wts, bals, 5_000e18, FEE);

        vaultFactory = new IndexYieldVaultFactory(pools);
    }

    function _accrueMultiYield() internal {
        _accruePoolFees(poolId, 2, 1_500);
    }

    function test_directionalMultiAssetLongBasketRebalanceWeightsAndProfitSweep() public {
        MockMultiAssetLane lane = _newMultiLane();
        MultiAssetDirectionalPerpStrategy strat = _deployDirectional(lane, true);
        IndexYieldVault v = _seedVault(address(strat));

        // Harvest real swap fees -> deposits ~$915 margin into isolated multi-asset lane
        _accrueMultiYield();
        uint256 usdcFee = _earnedToken(poolId, address(v), address(usdc));
        v.harvest("");
        assertGt(strat.depositedUsd6(), 500e6);

        // Permissionless rebalances open Long BTC (40%), Long ETH (30%), Long HYPE (30%)
        MultiAssetDirectionalPerpStrategy.ActionKind k0 = strat.rebalanceAsset(BTC);
        assertEq(
            uint256(k0), uint256(MultiAssetDirectionalPerpStrategy.ActionKind.OPEN_OR_SCALE_IN)
        );
        assertTrue(lane.orderAt(0).isBuy);
        assertFalse(lane.orderAt(0).reduceOnly);

        vm.warp(block.timestamp + 20);
        assertEq(
            uint256(strat.rebalanceAsset(ETH)),
            uint256(MultiAssetDirectionalPerpStrategy.ActionKind.OPEN_OR_SCALE_IN)
        );
        assertTrue(lane.orderAt(1).isBuy);

        // Curator lowers BTC weight from 40% to 10%, raises HYPE to 50% (within 60% cap)
        uint16[] memory nextW = new uint16[](3);
        nextW[0] = 1_000;
        nextW[1] = 4_000;
        nextW[2] = 5_000;
        vm.prank(curator);
        strat.setTargetWeights(nextW);

        // Exceeding maxAssetWeightBps (60%) reverts cleanly
        nextW[2] = 7_000;
        nextW[1] = 2_000;
        vm.prank(curator);
        vm.expectRevert(MultiAssetDirectionalPerpStrategy.InvalidWeights.selector);
        strat.setTargetWeights(nextW);

        // BTC is now overweight ($1,200 vs ~$300 target) -> permissionless WEIGHT_TRIM fires!
        lane.setMargin(1_000e6, 2_500e6, 200e6);
        lane.setPosition(BTC, 12, 1_200e6);
        vm.warp(block.timestamp + 20);
        assertEq(
            uint256(strat.rebalanceAsset(BTC)),
            uint256(MultiAssetDirectionalPerpStrategy.ActionKind.WEIGHT_TRIM)
        );
        assertFalse(lane.orderAt(2).isBuy); // Long trims by selling
        assertTrue(lane.orderAt(2).reduceOnly);

        // Rally creates profit above depositedUsd6 & drops lev < 2.5x -> PROFIT_WITHDRAW + sweep!
        lane.setMargin(2_000e6, 4_000e6, 500e6);
        vm.warp(block.timestamp + 20);
        assertEq(
            uint256(strat.rebalanceAsset(BTC)),
            uint256(MultiAssetDirectionalPerpStrategy.ActionKind.PROFIT_WITHDRAW)
        );
        assertGt(lane.lastWithdrawnUsd6(), 0);

        assertEq(v.rewardOwed(), usdcFee);
        usdc.mint(address(lane), 300e6);
        vm.prank(keeper);
        (uint256 sent, uint256 paid) = strat.sweepProfits();
        assertGt(sent, 290e6);
        assertGt(paid, 0);
        assertEq(v.rewardOwed() - usdcFee, sent);
    }

    function test_directionalMultiAssetShortOnlyBlocksLongAndOverheatedShortBasis() public {
        MockMultiAssetLane lane = _newMultiLane();
        MultiAssetDirectionalPerpStrategy strat = _deployDirectional(lane, false);
        IndexYieldVault v = _seedVault(address(strat));

        _accrueMultiYield();
        v.harvest("");

        // Overheated short basis (mark $95k vs oracle $100k => -5%) blocks opening Short BTC
        lane.setPrices(BTC, 95_000e18, 100_000e18);
        assertTrue(strat.isBasisOverheated(BTC));
        vm.expectRevert(MultiAssetDirectionalPerpStrategy.NoActionNeeded.selector);
        strat.rebalanceAsset(BTC);

        // Normal basis opens Short BTC (isBuy == false)
        lane.setPrices(BTC, 100_000e18, 100_000e18);
        strat.rebalanceAsset(BTC);
        assertFalse(lane.orderAt(0).isBuy);
        assertFalse(lane.orderAt(0).reduceOnly);

        // Unlisted asset rejected
        vm.expectRevert(MultiAssetDirectionalPerpStrategy.AssetNotAllowed.selector);
        strat.rebalanceAsset(UNLISTED);
    }

    function test_longShortMultiAssetPairTradeGuardrailsEmergencyAndProfitSkim() public {
        MockMultiAssetLane lane = _newMultiLane();
        MultiAssetLongShortPerpStrategy strat = _deployLongShort(lane);
        IndexYieldVault v = _seedVault(address(strat));

        _accrueMultiYield();
        uint256 usdcFee = _earnedToken(poolId, address(v), address(usdc));
        v.harvest("");
        lane.setMargin(1_000e6, 0, 1_000e6);

        // 1. Curator opens a Pair Trade: LONG HYPE ($1,500) + SHORT ETH ($1,500) = 3.0x gross!
        vm.prank(curator);
        strat.trade(HYPE, true, 1_500e6, false);
        assertTrue(lane.orderAt(0).isBuy);
        assertFalse(lane.orderAt(0).reduceOnly);

        lane.setMargin(1_000e6, 1_500e6, 600e6);
        lane.setPosition(HYPE, 30, 1_500e6);
        vm.warp(block.timestamp + 20);

        vm.prank(curator);
        strat.trade(ETH, false, 1_500e6, false);
        assertFalse(lane.orderAt(1).isBuy); // SHORT ETH!
        assertFalse(lane.orderAt(1).reduceOnly);

        // 2. Guardrails block non-curator, unlisted asset, per-asset cap, and gross lev cap!
        vm.prank(alice);
        vm.expectRevert(MultiAssetLongShortPerpStrategy.NotCurator.selector);
        strat.trade(BTC, true, 500e6, false);

        vm.warp(block.timestamp + 20);
        vm.prank(curator);
        vm.expectRevert(MultiAssetLongShortPerpStrategy.AssetNotAllowed.selector);
        strat.trade(UNLISTED, true, 500e6, false);

        // Max gross = 4x ($4,000), max single asset = 50% ($2,000): adding $600 to HYPE ($1,500)
        // breaches per-asset cap ($2,100 > $2,000)!
        lane.setMargin(1_000e6, 3_000e6, 250e6);
        lane.setPosition(ETH, -5, 1_500e6);
        vm.prank(curator);
        vm.expectRevert(MultiAssetLongShortPerpStrategy.AssetCapExceeded.selector);
        strat.trade(HYPE, true, 600e6, false);

        // Adding $1,200 BTC breaches gross leverage cap ($4,200 > $4,000)!
        vm.prank(curator);
        vm.expectRevert(MultiAssetLongShortPerpStrategy.LeverageCapExceeded.selector);
        strat.trade(BTC, true, 1_200e6, false);

        // 3. Drawdown pushes gross lev to 7.0x (> 6.0x emergency): keeper force-trims SHORT ETH!
        lane.setMargin(500e6, 3_500e6, 0);
        vm.prank(keeper);
        strat.emergencyDeleverage();
        assertTrue(lane.orderAt(2).isBuy); // Short closes by buying
        assertTrue(lane.orderAt(2).reduceOnly);

        // 4. Rally builds profit above depositedUsd6 -> permissionless skimProfits + sweepProfits!
        lane.setMargin(2_500e6, 2_000e6, 1_500e6);
        vm.warp(block.timestamp + 20);
        vm.prank(keeper);
        uint64 skimmed = strat.skimProfits();
        assertGt(skimmed, 500e6);

        assertEq(v.rewardOwed(), usdcFee);
        usdc.mint(address(lane), uint256(skimmed));
        vm.prank(keeper);
        (uint256 sent,) = strat.sweepProfits();
        assertGt(sent, 0);
        assertEq(v.rewardOwed() - usdcFee, sent);
    }

    function _newMultiLane() internal returns (MockMultiAssetLane lane) {
        lane = new MockMultiAssetLane();
        lane.setPrices(BTC, 100_000e18, 100_000e18);
        lane.setPrices(ETH, 3_000e18, 3_000e18);
        lane.setPrices(HYPE, 50e18, 50e18);
    }

    function _deployDirectional(MockMultiAssetLane lane, bool isLong)
        internal
        returns (MultiAssetDirectionalPerpStrategy)
    {
        uint32[] memory list = new uint32[](3);
        list[0] = BTC;
        list[1] = ETH;
        list[2] = HYPE;
        uint16[] memory w = new uint16[](3);
        w[0] = 4_000;
        w[1] = 3_000;
        w[2] = 3_000;

        return new MultiAssetDirectionalPerpStrategy(
            MultiAssetDirectionalPerpStrategy.DirectionalConfig({
                indexPool: address(pool),
                oracle: oracle,
                maxSlippageBps: 100,
                curator: curator,
                lane: lane,
                fundingToken: address(usdc),
                rewardToken: address(usdc),
                spotSwapPool: address(0),
                spotSwapAdapter: ISwapAdapter(address(0)),
                swapRoute: "",
                isLong: isLong,
                assets: list,
                targetWeightsBps: w,
                maxAssetWeightBps: 6_000,
                minLeverageBps: 25_000,
                targetLeverageBps: 30_000,
                maxLeverageBps: 40_000,
                emergencyLeverageBps: 60_000,
                profitSkimBps: 5_000,
                maxBasisBps: 100,
                maxOrderPremiumBps: 100,
                sweepBountyBps: 50,
                minOrderNotionalUsd6: 25e6,
                minSkimUsd6: 25e6,
                actionCooldown: 15
            })
        );
    }

    function _deployLongShort(MockMultiAssetLane lane)
        internal
        returns (MultiAssetLongShortPerpStrategy)
    {
        uint32[] memory list = new uint32[](3);
        list[0] = BTC;
        list[1] = ETH;
        list[2] = HYPE;

        return new MultiAssetLongShortPerpStrategy(
            MultiAssetLongShortPerpStrategy.LongShortConfig({
                indexPool: address(pool),
                oracle: oracle,
                maxSlippageBps: 100,
                curator: curator,
                lane: lane,
                fundingToken: address(usdc),
                rewardToken: address(usdc),
                spotSwapPool: address(0),
                spotSwapAdapter: ISwapAdapter(address(0)),
                swapRoute: "",
                assets: list,
                maxGrossLeverageBps: 40_000,
                skimMaxLeverageBps: 30_000,
                emergencyLeverageBps: 60_000,
                maxAssetNotionalBps: 5_000,
                profitSkimBps: 5_000,
                maxBasisBps: 100,
                maxOrderPremiumBps: 100,
                sweepBountyBps: 50,
                minOrderNotionalUsd6: 25e6,
                minSkimUsd6: 25e6,
                actionCooldown: 15
            })
        );
    }

    function _seedVault(address strat) internal returns (IndexYieldVault v) {
        IndexYieldVault.Config memory cfg = IndexYieldVault.Config({
            name: "Multi-Asset Perp Vault",
            symbol: "mpIDX",
            indexPool: address(pool),
            strategy: strat,
            curator: curator,
            rewardPeriod: 1 days,
            feeBps: 0,
            keeperBountyBps: 0,
            minHarvestShares: 1e14
        });
        v = IndexYieldVault(vaultFactory.createVault(cfg));
        MultiAssetDirectionalPerpStrategy(strat).bindVault(address(v));
        pool.transfer(curator, 1_000e18);
        vm.startPrank(curator);
        pool.approve(address(v), 1_000e18);
        v.seed(1_000e18, curator);
        vm.stopPrank();
    }
}
