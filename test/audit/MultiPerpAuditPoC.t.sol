// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { ISwapAdapter } from "../../src/interfaces/ISwapAdapter.sol";
import { BaseAccumulationStrategy } from "../../src/strategies/BaseAccumulationStrategy.sol";
import { MockERC20 } from "../mocks/MockERC20.sol";
import { CoreWriterLib } from "../../src/elysium/CoreWriterLib.sol";
import { CoreWriterPerpLane } from "../../src/elysium/CoreWriterPerpLane.sol";
import { HyperCorePrecompiles } from "../../src/elysium/HyperCorePrecompiles.sol";
import { IPerpExecutionLane } from "../../src/interfaces/IPerpExecutionLane.sol";
import {
    MultiAssetDirectionalPerpStrategy as Directional
} from "../../src/strategies/MultiAssetDirectionalPerpStrategy.sol";
import {
    MultiAssetLongShortPerpStrategy as LongShort
} from "../../src/strategies/MultiAssetLongShortPerpStrategy.sol";
import { IndexYieldVault } from "../../src/vault/IndexYieldVault.sol";
import {
    MockMultiAssetLane,
    MultiAssetPerpStrategiesTest
} from "../MultiAssetPerpStrategies.t.sol";
import {
    MockCoreWriter,
    MockPositionPrecompile,
    MockUint64Precompile
} from "../mocks/MockHyperCorePrecompiles.sol";

/// @notice USDC -> WETH adapter at $3,000. The fixed route pays the fair amount; any other
/// route pays exactly the caller's floor, like a pool the caller controls.
contract MockRouteAdapter is ISwapAdapter {
    bytes32 internal constant FIXED = keccak256("fixed");
    uint256 public keepBps;

    function setKeepBps(uint256 next) external {
        keepBps = next;
    }

    function checkRoute(address, address, bytes calldata swapData) external pure {
        require(keccak256(swapData) == FIXED, "route");
    }

    function swap(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient,
        bytes calldata swapData
    ) external returns (uint256 amountOut) {
        SafeTransferLib.safeTransferFrom(tokenIn, msg.sender, address(this), amountIn);
        uint256 back = amountIn * keepBps / 10_000;
        if (back != 0) SafeTransferLib.safeTransfer(tokenIn, msg.sender, back);
        amountOut = keccak256(swapData) == FIXED ? amountIn * 1e12 / 3_000 : minAmountOut;
        MockERC20(tokenOut).mint(recipient, amountOut);
    }
}

/// @notice Regression tests for the audit of commit fb4dba8 (multi-asset perp strategies; mock
/// lane and helpers from the main suite).
contract MultiPerpStrategyAuditPoC is MultiAssetPerpStrategiesTest {
    address internal attacker = address(0xBAD);

    function _funded(bool directional, bool small)
        internal
        returns (MockMultiAssetLane lane, address strat)
    {
        lane = _newMultiLane();
        strat = directional
            ? address(_deployDirectional(lane, true))
            : address(_deployLongShort(lane));
        IndexYieldVault v = _seedVault(strat);
        if (small) _accruePoolFees(poolId, 1, 300);
        else _accrueMultiYield();
        v.harvest("");
    }

    function _deploySwappingLongShort(
        IPerpExecutionLane lane,
        MockRouteAdapter adapter,
        bytes memory route
    ) internal returns (LongShort) {
        uint32[] memory list = new uint32[](1);
        list[0] = ETH;
        return new LongShort(
            LongShort.LongShortConfig({
                indexPool: address(pool),
                oracle: oracle,
                maxSlippageBps: 100,
                curator: curator,
                lane: lane,
                fundingToken: address(usdc),
                rewardToken: address(weth),
                spotSwapPool: address(0),
                spotSwapAdapter: adapter,
                swapRoute: route,
                assets: list,
                maxGrossLeverageBps: 40_000,
                skimMaxLeverageBps: 30_000,
                emergencyLeverageBps: 60_000,
                maxAssetNotionalBps: 5_000,
                profitSkimBps: 5_000,
                maxBasisBps: 100,
                maxOrderPremiumBps: 100,
                sweepBountyBps: 0,
                minOrderNotionalUsd6: 25e6,
                minSkimUsd6: 25e6,
                actionCooldown: 15
            })
        );
    }

    /// D-01 fixed on the sweep path: the keeper sweep uses the fixed route and nobody, the
    /// curator included, can override it. A caller-chosen route used to take the whole 1%.
    function test_D01_sweepUsesFixedRouteAndNobodyOverrides() public {
        MockRouteAdapter adapter = new MockRouteAdapter();
        MockMultiAssetLane lane = _newMultiLane();
        vm.expectRevert(bytes("route"));
        _deploySwappingLongShort(lane, adapter, "own");

        LongShort strat = _deploySwappingLongShort(lane, adapter, "fixed");
        IndexYieldVault v = _seedVault(address(strat));
        usdc.mint(address(strat), 300e6);

        vm.prank(attacker);
        vm.expectRevert(BaseAccumulationStrategy.NotRouteCurator.selector);
        strat.sweepProfits(0, "own");
        vm.prank(curator);
        vm.expectRevert(BaseAccumulationStrategy.RouteIsFixed.selector);
        strat.sweepProfits(0, "own");

        vm.prank(attacker);
        (uint256 sent,) = strat.sweepProfits();
        assertEq(sent, 0.1e18, "fair output through the fixed route");
        assertEq(weth.balanceOf(address(v)), 0.1e18);
    }

    /// D-01: with no fixed route (a per-swap aggregator adapter) only the curator can sweep
    /// through the adapter, and the oracle floor still bounds what the route may cost.
    function test_D01_sweepWithoutFixedRouteIsCuratorOnly() public {
        MockRouteAdapter adapter = new MockRouteAdapter();
        LongShort strat = _deploySwappingLongShort(_newMultiLane(), adapter, "");
        _seedVault(address(strat));
        usdc.mint(address(strat), 300e6);

        vm.prank(attacker);
        vm.expectRevert(BaseAccumulationStrategy.NotRouteCurator.selector);
        strat.sweepProfits(0, "own");

        vm.prank(curator);
        (uint256 sent,) = strat.sweepProfits(0, "own");
        assertEq(sent, 0.099e18, "bound by the oracle floor");
    }

    /// A basket asset the real lane cannot read would block the emergency path (it reads every
    /// leg), so the strategy refuses to deploy until the lane has that asset's decimals.
    function test_basketAssetMustBeConfiguredOnLane() public {
        vm.etch(HyperCorePrecompiles.POSITION, address(new MockPositionPrecompile()).code);
        CoreWriterPerpLane real = new CoreWriterPerpLane(
            CoreWriterPerpLane.CoreLaneConfig({
                coreWriter: address(0),
                coreBridgeTarget: address(0x2222222222222222222222222222222222222222),
                coreUsdcToken: 0,
                perpAsset: BTC,
                perpPriceDecimals: 1,
                perpSzDecimals: 5,
                curator: curator,
                positionTarget: address(0),
                withdrawableTarget: address(0),
                marginSummaryTarget: address(0),
                markPxTarget: address(0),
                oraclePxTarget: address(0)
            })
        );
        MockRouteAdapter adapter = new MockRouteAdapter();
        vm.expectRevert(
            abi.encodeWithSelector(CoreWriterPerpLane.AssetNotConfigured.selector, ETH)
        );
        _deploySwappingLongShort(real, adapter, "fixed");

        vm.prank(curator);
        real.setAssetDecimals(ETH, 2, 4);
        _deploySwappingLongShort(real, adapter, "fixed");
    }

    /// D-14 fixed: a swap that hands input back unspent reverts; nothing downstream reuses it.
    function test_D14_sweepRevertsOnUnspentInput() public {
        MockRouteAdapter adapter = new MockRouteAdapter();
        LongShort strat = _deploySwappingLongShort(_newMultiLane(), adapter, "fixed");
        _seedVault(address(strat));
        usdc.mint(address(strat), 300e6);
        adapter.setKeepBps(1_000);

        vm.expectRevert(
            abi.encodeWithSelector(BaseAccumulationStrategy.UnspentInput.selector, 30e6)
        );
        strat.sweepProfits();
    }

    /// D-03 fixed: at 3.5x (target 3x, max 4x, emergency 6x) with the basket exactly on weight,
    /// nobody can make the strategy sell into the drawdown. An overweight leg is still trimmed.
    function test_D03_directionalHoldsOnWeightBasketInDrawdown() public {
        (MockMultiAssetLane lane, address s) = _funded(true, false);
        Directional strat = Directional(s);

        lane.setMargin(800e6, 2_800e6, 0); // 3.5x, equity below deposited (drawdown)
        lane.setPosition(BTC, 11, 1_120e6); // exactly 40 / 30 / 30
        lane.setPosition(ETH, 28, 840e6);
        lane.setPosition(HYPE, 1680, 840e6);

        uint32[3] memory all = [BTC, ETH, HYPE];
        for (uint256 i; i < 3; i++) {
            assertEq(
                uint256(strat.planAssetAction(all[i]).kind),
                uint256(Directional.ActionKind.NONE)
            );
        }
        vm.prank(attacker);
        vm.expectRevert(Directional.NoActionNeeded.selector);
        strat.rebalanceAsset(BTC);

        // Same leverage, BTC at 55% of the book (weight 40%): trimmed by its excess share only.
        lane.setPosition(BTC, 15, 1_540e6);
        lane.setPosition(ETH, 21, 630e6);
        lane.setPosition(HYPE, 1260, 630e6);
        Directional.AssetPlan memory plan = strat.planAssetAction(BTC);
        assertEq(uint256(plan.kind), uint256(Directional.ActionKind.WEIGHT_TRIM));
        assertEq(plan.orderNotionalUsd6, 1_540e6 - 1_120e6);
    }

    /// D-03: the fix must not sell a leg that was filled before the others. BTC alone at its
    /// target is 100% of the book but is held, and the empty legs are still opened.
    function test_D03_directionalDoesNotTrimFirstFilledLeg() public {
        (MockMultiAssetLane lane, address s) = _funded(true, false);
        Directional strat = Directional(s);
        uint256 dep = strat.depositedUsd6();
        uint256 btcTarget = dep * 3 * 4_000 / 10_000;

        lane.setMargin(int64(uint64(dep)), uint64(btcTarget), 0);
        lane.setPosition(BTC, 1, uint64(btcTarget));
        assertEq(uint256(strat.planAssetAction(BTC).kind), uint256(Directional.ActionKind.NONE));
        assertEq(
            uint256(strat.planAssetAction(ETH).kind),
            uint256(Directional.ActionKind.OPEN_OR_SCALE_IN)
        );
    }

    /// D-15 fixed: a profit too small to skim no longer stops the weight trim and scale-in.
    function test_D15_directionalSmallProfitDoesNotBlockRebalance() public {
        (MockMultiAssetLane lane, address s) = _funded(true, true);
        Directional strat = Directional(s);

        uint256 dep = strat.depositedUsd6();
        uint256 eq = dep + 30e6; // profit 30 >= minSkim 25, but the skim share is below it
        uint256 ntl = eq * 24 / 10; // 2.4x < min 2.5x
        lane.setPosition(BTC, 1, uint64(ntl)); // HYPE leg is empty, target is 30%
        lane.setMargin(int64(uint64(eq)), uint64(ntl), 0);
        assertEq(
            uint256(strat.planAssetAction(HYPE).kind),
            uint256(Directional.ActionKind.OPEN_OR_SCALE_IN)
        );
        assertEq(
            uint256(strat.planAssetAction(BTC).kind),
            uint256(Directional.ActionKind.WEIGHT_TRIM)
        );
    }

    /// D-05 fixed: the contract trims the largest leg, so a $30 dust leg cannot be used to burn
    /// the cooldown while the $3,470 leg stays open.
    function test_D05_longShortEmergencyTrimsLargestLeg() public {
        (MockMultiAssetLane lane, address s) = _funded(false, false);
        LongShort strat = LongShort(s);

        lane.setMargin(500e6, 3_500e6, 0); // 7x > 6x emergency
        lane.setPosition(HYPE, 60, 30e6);
        lane.setPosition(ETH, -115, 3_470e6);

        vm.prank(attacker);
        strat.emergencyDeleverage();
        assertEq(lane.orderAt(0).asset, ETH);
        assertTrue(lane.orderAt(0).isBuy);
        assertTrue(lane.orderAt(0).reduceOnly);

        // Core fills are asynchronous: the valve keeps its own cooldown against order stacking.
        vm.expectRevert(LongShort.CooldownActive.selector);
        strat.emergencyDeleverage();
    }

    /// D-05 fixed on the directional strategy: the caller's asset is ignored in an emergency.
    function test_D05_directionalEmergencyTrimsLargestLeg() public {
        (MockMultiAssetLane lane, address s) = _funded(true, false);
        Directional strat = Directional(s);

        lane.setMargin(500e6, 3_500e6, 0);
        lane.setPosition(HYPE, 60, 30e6);
        lane.setPosition(BTC, 3, 3_470e6);

        vm.prank(attacker);
        assertEq(
            uint256(strat.rebalanceAsset(HYPE)), uint256(Directional.ActionKind.DELEVERAGE)
        );
        assertEq(lane.orderAt(0).asset, BTC);
    }

    /// D-04 fixed: the permissionless skim stops at `skimMaxLeverageBps` (3x) instead of the 4x
    /// gross cap, and does not start the emergency valve's cooldown.
    function test_D04_longShortSkimStopsBelowGrossCapAndLeavesValveOpen() public {
        (MockMultiAssetLane lane, address s) = _funded(false, false);
        LongShort strat = LongShort(s);

        lane.setMargin(3_000e6, 8_000e6, 3_000e6); // 2.67x, ~$2.1k unrealised profit
        vm.prank(attacker);
        uint64 skimmed = strat.skimProfits();
        // 8,000 / 3x = 2,666.67 minimum equity, so at most 333.33 may leave.
        assertEq(skimmed, 333_333_333);

        // A drop past 6x right after the skim can be deleveraged at once.
        lane.setPosition(ETH, -100, 8_000e6);
        lane.setMargin(1_300e6, 8_000e6, 0);
        vm.prank(keeper);
        strat.emergencyDeleverage();
        assertEq(lane.orderAt(0).asset, ETH);
    }

    /// D-04 fixed: the share of profit left behind is booked as margin, so repeated skims of the
    /// same profit pay out once. Before the fix each call took half of what was left.
    function test_D04_longShortRepeatedSkimsDoNotStripProfit() public {
        (MockMultiAssetLane lane, address s) = _funded(false, false);
        LongShort strat = LongShort(s);
        uint256 dep = strat.depositedUsd6();

        // Flat book with $1,000 of realised profit; skim share is 50%.
        int64 equity = int64(uint64(dep + 1_000e6));
        lane.setMargin(equity, 0, uint64(equity));
        vm.prank(attacker);
        assertEq(strat.skimProfits(), 500e6);
        assertEq(strat.depositedUsd6(), dep + 500e6);

        // The lane now holds deposited + the compounded $500: nothing is left to skim.
        lane.setMargin(equity - 500e6, 0, uint64(equity - 500e6));
        vm.warp(block.timestamp + 20);
        vm.prank(attacker);
        vm.expectRevert(LongShort.NothingToSkim.selector);
        strat.skimProfits();
    }
}

/// @notice Audit PoCs against the real `CoreWriterPerpLane` with etched precompile mocks.
contract MultiPerpLaneAuditPoC is Test {
    uint32 internal constant BTC = 0;
    uint32 internal constant ETH = 1;
    address internal laneCurator = address(0x1A9E);
    CoreWriterPerpLane internal lane;

    function setUp() public {
        vm.etch(HyperCorePrecompiles.POSITION, address(new MockPositionPrecompile()).code);
        vm.etch(HyperCorePrecompiles.MARK_PX, address(new MockUint64Precompile()).code);
        vm.etch(HyperCorePrecompiles.ORACLE_PX, address(new MockUint64Precompile()).code);
        vm.etch(CoreWriterLib.CORE_WRITER, address(new MockCoreWriter()).code);
        // Lane defaults are BTC's: szDecimals 5, price decimals 1.
        lane = new CoreWriterPerpLane(
            CoreWriterPerpLane.CoreLaneConfig({
                coreWriter: address(0),
                coreBridgeTarget: address(0x2222222222222222222222222222222222222222),
                coreUsdcToken: 0,
                perpAsset: BTC,
                perpPriceDecimals: 1,
                perpSzDecimals: 5,
                curator: laneCurator,
                positionTarget: address(0),
                withdrawableTarget: address(0),
                marginSummaryTarget: address(0),
                markPxTarget: address(0),
                oraclePxTarget: address(0)
            })
        );
        // ETH: szDecimals 4, so HyperCore reports $3,000.00 as 300_000 (2 price decimals).
        MockUint64Precompile(HyperCorePrecompiles.MARK_PX).setPrice(ETH, 300_000);
        MockUint64Precompile(HyperCorePrecompiles.ORACLE_PX).setPrice(ETH, 300_000);
    }

    /// D-02 fixed: an asset without `setAssetDecimals` is refused everywhere instead of being
    /// quoted with another market's decimals (a $3,000 ETH buy used to become 0.1 ETH at $30,300).
    function test_unconfiguredAssetIsRefused() public {
        bytes memory err =
            abi.encodeWithSelector(CoreWriterPerpLane.AssetNotConfigured.selector, ETH);
        vm.expectRevert(err);
        lane.quoteOrder(ETH, 3_000e6, true, 100);
        vm.expectRevert(err);
        lane.prices(ETH);
        vm.expectRevert(err);
        lane.livePosition(ETH);

        vm.prank(laneCurator);
        lane.setAssetDecimals(ETH, 2, 4);
        (uint64 px, uint64 sz) = lane.quoteOrder(ETH, 3_000e6, true, 100);
        assertEq(px, 3_030e8);
        assertEq(sz, 1e8);
    }

    /// D-02 fixed: decimals are set once, so the lane curator cannot rescale a live asset and
    /// turn the strategy's 1% premium cap into a 100x limit.
    function test_laneCuratorCannotRescaleLiveAsset() public {
        vm.startPrank(laneCurator);
        lane.setAssetDecimals(ETH, 2, 4);
        vm.expectRevert(
            abi.encodeWithSelector(CoreWriterPerpLane.AssetAlreadyConfigured.selector, ETH)
        );
        lane.setAssetDecimals(ETH, 0, 6);
        // The constructor's asset is locked the same way.
        vm.expectRevert(
            abi.encodeWithSelector(CoreWriterPerpLane.AssetAlreadyConfigured.selector, BTC)
        );
        lane.setAssetDecimals(BTC, 2, 4);
        vm.stopPrank();
    }

    /// D-17 fixed: ids above uint16 cannot be configured, so `livePosition` can no longer value
    /// id 65537 with asset 1's position.
    function test_assetIdAboveUint16IsRejected() public {
        vm.prank(laneCurator);
        vm.expectRevert(CoreWriterPerpLane.InvalidParams.selector);
        lane.setAssetDecimals(65_537, 2, 4);
        vm.expectRevert(
            abi.encodeWithSelector(CoreWriterPerpLane.AssetNotConfigured.selector, 65_537)
        );
        lane.livePosition(65_537);
    }
}
