// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { CoreWriterLib } from "../src/elysium/CoreWriterLib.sol";
import { CoreWriterPerpLane } from "../src/elysium/CoreWriterPerpLane.sol";
import { HyperCoreOracle } from "../src/elysium/HyperCoreOracle.sol";
import { HyperCorePrecompiles } from "../src/elysium/HyperCorePrecompiles.sol";
import {
    IPerpExecutionCallback,
    IPerpExecutionLane
} from "../src/interfaces/IPerpExecutionLane.sol";
import { ChainlinkOracle } from "../src/oracles/ChainlinkOracle.sol";
import { PerpRatchetStrategy } from "../src/strategies/PerpRatchetStrategy.sol";
import { IndexYieldVault } from "../src/vault/IndexYieldVault.sol";
import { IndexYieldVaultFactory } from "../src/vault/IndexYieldVaultFactory.sol";
import { MockERC20 } from "./mocks/MockERC20.sol";
import {
    MockCoreWriter,
    MockMarginSummaryPrecompile,
    MockPositionPrecompile,
    MockUint64Precompile,
    MockWithdrawablePrecompile
} from "./mocks/MockHyperCorePrecompiles.sol";
import { MockIndexPool, MockIndexPoolFactory } from "./mocks/MockIndexPool.sol";

contract PerpRatchetStrategyTest is Test {
    MockERC20 internal usdc;
    MockERC20 internal whype;
    MockIndexPool internal pool;
    MockIndexPoolFactory internal poolFactory;
    IndexYieldVaultFactory internal vaultFactory;
    HyperCoreOracle internal oracle;

    CoreWriterPerpLane internal lane;
    PerpRatchetStrategy internal strategy;
    IndexYieldVault internal vault;

    address internal admin = address(0xAD11);
    address internal curator = address(0xC0FFEE);
    address internal alice = address(0xA11CE);
    address internal keeper = address(0xBEEF);
    address internal bridgeAddr = address(0x2222222222222222222222222222222222222222);

    uint32 internal constant HYPE_PERP = 159;

    function setUp() public {
        vm.etch(HyperCorePrecompiles.POSITION, address(new MockPositionPrecompile()).code);
        vm.etch(
            HyperCorePrecompiles.WITHDRAWABLE, address(new MockWithdrawablePrecompile()).code
        );
        vm.etch(
            HyperCorePrecompiles.ACCOUNT_MARGIN_SUMMARY,
            address(new MockMarginSummaryPrecompile()).code
        );
        vm.etch(HyperCorePrecompiles.MARK_PX, address(new MockUint64Precompile()).code);
        vm.etch(HyperCorePrecompiles.ORACLE_PX, address(new MockUint64Precompile()).code);
        vm.etch(HyperCorePrecompiles.SPOT_PX, address(new MockUint64Precompile()).code);
        vm.etch(CoreWriterLib.CORE_WRITER, address(new MockCoreWriter()).code);

        usdc = new MockERC20("USDC", "USDC", 6);
        whype = new MockERC20("WHYPE", "WHYPE", 18);

        oracle = new HyperCoreOracle(admin, address(0), address(0), address(0), address(0));
        vm.startPrank(admin);
        oracle.setFixedFeed(address(usdc), 1e18);
        oracle.setFeed(address(whype), HyperCoreOracle.FeedKind.SPOT_PX, 107, 6, 0);
        vm.stopPrank();

        // HYPE = $50 across mark, oracle, and spot (priceDecimals = 4 for perp: 500_000 = $50.00)
        MockUint64Precompile(HyperCorePrecompiles.MARK_PX).setPrice(HYPE_PERP, 500_000);
        MockUint64Precompile(HyperCorePrecompiles.ORACLE_PX).setPrice(HYPE_PERP, 500_000);
        MockUint64Precompile(HyperCorePrecompiles.SPOT_PX).setPrice(107, 50_000_000);

        address[] memory toks = new address[](2);
        toks[0] = address(usdc);
        toks[1] = address(whype);
        uint256[] memory wts = new uint256[](2);
        wts[0] = 0.5e18;
        wts[1] = 0.5e18;
        uint256[] memory bals = new uint256[](2);
        bals[0] = 5_000_000e6;
        bals[1] = 100_000e18;

        pool = new MockIndexPool(toks, wts, bals, 1_000_000e18, 3e15);
        usdc.mint(address(pool), bals[0]);
        whype.mint(address(pool), bals[1]);
        pool.setRefPrice(address(usdc), 1e18);
        pool.setRefPrice(address(whype), 50e18);

        poolFactory = new MockIndexPoolFactory();
        poolFactory.registerPool(address(pool), true);
        vaultFactory = new IndexYieldVaultFactory(poolFactory);

        // Deploy Model C in Ratchet-to-Spot mode: index yield -> 3x Long HYPE perp -> WHYPE!
        (lane, strategy, vault) = _deployStack(address(whype), true);
    }

    function _coreLaneCfg() internal view returns (CoreWriterPerpLane.CoreLaneConfig memory) {
        return CoreWriterPerpLane.CoreLaneConfig({
            coreWriter: address(0),
            coreBridgeTarget: bridgeAddr,
            coreUsdcToken: 0,
            perpPriceDecimals: 4,
            perpSzDecimals: 2,
            curator: curator,
            positionTarget: address(0),
            withdrawableTarget: address(0),
            marginSummaryTarget: address(0),
            markPxTarget: address(0),
            oraclePxTarget: address(0)
        });
    }

    function _deployStack(address rewardTok, bool isLong)
        internal
        returns (CoreWriterPerpLane l, PerpRatchetStrategy s, IndexYieldVault v)
    {
        l = new CoreWriterPerpLane(_coreLaneCfg());
        PerpRatchetStrategy.RatchetConfig memory cfg = PerpRatchetStrategy.RatchetConfig({
            indexPool: address(pool),
            oracle: oracle,
            maxSlippageBps: 100,
            curator: curator,
            lane: l,
            fundingToken: address(usdc),
            rewardToken: rewardTok,
            spotSwapPool: rewardTok == address(usdc) ? address(0) : address(pool),
            perpAsset: HYPE_PERP,
            isLong: isLong,
            minLeverageBps: 26_000, // 2.6x triggers profit ratchet
            targetLeverageBps: 30_000, // 3.0x target
            maxLeverageBps: 40_000, // 4.0x stops adding size (margin defense)
            emergencyLeverageBps: 60_000, // 6.0x triggers emergency deleverage
            profitSkimBps: 10_000, // skim 100% of excess equity above targetLev
            maxBasisBps: 100, // 1% max adverse basis
            maxOrderPremiumBps: 100, // 1% IOC price tolerance
            sweepBountyBps: 50, // 0.5% keeper bounty on profit sweep
            minOrderNotionalUsd6: 15e6,
            minSkimUsd6: 10e6,
            actionCooldown: 15
        });
        s = new PerpRatchetStrategy(cfg);
        l.bindStrategy(address(s));

        IndexYieldVault.Config memory vCfg = IndexYieldVault.Config({
            name: "3x HYPE Ratchet Vault",
            symbol: "rHYPE3x",
            indexPool: address(pool),
            strategy: address(s),
            curator: curator,
            rewardPeriod: 3 days,
            feeBps: 500,
            keeperBountyBps: 0,
            minHarvestShares: 1e15
        });
        v = IndexYieldVault(vaultFactory.createVault(vCfg));
        s.bindVault(address(v));

        pool.transfer(curator, 10_000e18);
        pool.transfer(alice, 100_000e18);

        vm.startPrank(curator);
        pool.approve(address(v), 1_000e18);
        v.seed(1_000e18, curator);
        vm.stopPrank();

        vm.startPrank(alice);
        pool.approve(address(v), 9_000e18);
        v.deposit(9_000e18, alice);
        vm.stopPrank();
    }

    function test_harvestOpens3xLongFromFlat() public {
        // 10% index growth -> ~$9,090 harvested -> 3x notional ~$27,270 (~545 HYPE)
        pool.setGrowthIndex(1.1e18);
        vm.prank(keeper);
        vault.harvest("");

        assertGt(usdc.balanceOf(bridgeAddr), 9_000e6);
        assertEq(usdc.allowance(address(strategy), address(lane)), 0);

        MockCoreWriter writer = MockCoreWriter(CoreWriterLib.CORE_WRITER);
        // Action 0: usdClassTransfer(toPerp), Action 1: limitOrder(isBuy, !reduceOnly)
        assertEq(writer.actionCount(), 2);
        assertEq(writer.actionAt(0).actionId, CoreWriterLib.ACTION_USD_CLASS_TRANSFER);
        assertEq(writer.actionAt(1).actionId, CoreWriterLib.ACTION_LIMIT_ORDER);

        (uint32 asset, bool buy, uint64 px, uint64 sz, bool ro, uint8 tif,) = abi.decode(
            writer.actionAt(1).payload, (uint32, bool, uint64, uint64, bool, uint8, uint128)
        );
        assertEq(asset, HYPE_PERP);
        assertTrue(buy);
        assertEq(px, 50_50000000); // $50 * 1.01
        assertGt(sz, 540e8);
        assertFalse(ro);
        assertEq(tif, CoreWriterLib.TIF_IOC);
    }

    function test_marginDefenseModeNeverAddsSizeWhenUnderwater() public {
        // Underwater: $500 equity, $2,250 notional => 4.5x (> 4.0x max, < 6.0x emergency)
        MockMarginSummaryPrecompile(HyperCorePrecompiles.ACCOUNT_MARGIN_SUMMARY)
            .setSummary(address(lane), 500e6, 200e6, 2_250e6, 500e6);

        PerpRatchetStrategy.Plan memory plan = strategy.planAction(100e6);
        assertEq(uint256(plan.kind), uint256(PerpRatchetStrategy.ActionKind.MARGIN_ONLY));
        assertEq(plan.orderNotionalUsd6, 0);

        // Execute harvest -> deposits margin ONLY (usdClassTransfer, no order)
        pool.setGrowthIndex(1.01e18);
        vm.prank(keeper);
        vault.harvest("");

        MockCoreWriter writer = MockCoreWriter(CoreWriterLib.CORE_WRITER);
        assertEq(writer.actionCount(), 1);
        assertEq(writer.actionAt(0).actionId, CoreWriterLib.ACTION_USD_CLASS_TRANSFER);
    }

    function test_emergencyDeleverageReducesRiskOnSevereDrawdown() public {
        // Equity $200, Notional $1,500 => 7.5x (> emergency 6.0x)
        MockMarginSummaryPrecompile(HyperCorePrecompiles.ACCOUNT_MARGIN_SUMMARY)
            .setSummary(address(lane), 200e6, 150e6, 1_500e6, 200e6);

        vm.warp(block.timestamp + 30);
        PerpRatchetStrategy.ActionKind act = strategy.rebalance();
        assertEq(uint256(act), uint256(PerpRatchetStrategy.ActionKind.DELEVERAGE));

        MockCoreWriter writer = MockCoreWriter(CoreWriterLib.CORE_WRITER);
        assertEq(writer.actionCount(), 1);
        (, bool isBuy,, uint64 sz, bool reduceOnly,,) = abi.decode(
            writer.actionAt(0).payload, (uint32, bool, uint64, uint64, bool, uint8, uint128)
        );
        assertFalse(isBuy); // Long reduces by selling
        assertTrue(reduceOnly);
        // Trim $1,500 - (3x * $200) = $900 notional => 18 HYPE
        assertEq(sz, 18e8);
    }

    function test_basisGuardBlocksChasingOverheatedPerp() public {
        // Mark price $51.50 vs Oracle $50.00 => +3% basis (> 1% maxBasisBps)
        MockUint64Precompile(HyperCorePrecompiles.MARK_PX).setPrice(HYPE_PERP, 515_000);
        assertTrue(strategy.isBasisOverheated());

        PerpRatchetStrategy.Plan memory plan = strategy.planAction(1_000e6);
        assertEq(uint256(plan.kind), uint256(PerpRatchetStrategy.ActionKind.MARGIN_ONLY));
    }

    function test_profitRatchetTrimWithdrawAndRatchetToSpotSweep() public {
        // Rally: $1,300 equity, $3,300 notional => 2.538x (< 2.6x minLev).
        // Needed equity at 3.0x = $1,100 => excess = $200 skim.
        MockMarginSummaryPrecompile(HyperCorePrecompiles.ACCOUNT_MARGIN_SUMMARY)
            .setSummary(address(lane), 1_300e6, 1_100e6, 3_300e6, 1_300e6);
        // Step 1: only $5 withdrawable (below the $10 minimum skim) -> a small reduceOnly
        // PROFIT_TRIM frees margin. Anything at or above the minimum is withdrawn directly.
        MockWithdrawablePrecompile(HyperCorePrecompiles.WITHDRAWABLE)
            .setWithdrawable(address(lane), 5e6);

        vm.warp(block.timestamp + 30);
        PerpRatchetStrategy.ActionKind step1 = strategy.rebalance();
        assertEq(uint256(step1), uint256(PerpRatchetStrategy.ActionKind.PROFIT_TRIM));

        // Cooldown prevents duplicate dispatch in the next 100 ms block
        vm.expectRevert(PerpRatchetStrategy.CooldownActive.selector);
        strategy.rebalance();

        // Callback from ElysiumCoreWriter / lane confirms fill and clears cooldown immediately!
        bytes32 pending = strategy.pendingIntentId();
        vm.prank(address(lane));
        strategy.onOrderReceipt(
            pending, 1, IPerpExecutionCallback.ReceiptStatus.FILLED, 9e8, 50_00000000
        );

        // Step 2: withdrawable is now $250 (>= $200 skim) -> PROFIT_WITHDRAW fires immediately!
        MockWithdrawablePrecompile(HyperCorePrecompiles.WITHDRAWABLE)
            .setWithdrawable(address(lane), 250e6);
        PerpRatchetStrategy.ActionKind step2 = strategy.rebalance();
        assertEq(uint256(step2), uint256(PerpRatchetStrategy.ActionKind.PROFIT_WITHDRAW));

        MockCoreWriter writer = MockCoreWriter(CoreWriterLib.CORE_WRITER);
        // Action 0 = reduceOnly trim; Action 1 = usdClassTransfer(false); Action 2 = spotSend
        assertEq(writer.actionCount(), 3);
        assertEq(writer.actionAt(1).actionId, CoreWriterLib.ACTION_USD_CLASS_TRANSFER);
        assertEq(writer.actionAt(2).actionId, CoreWriterLib.ACTION_SPOT_SEND);

        // Step 3: Bridged $200 USDC arrives -> keeper sweeps into Ratchet-to-Spot WHYPE
        usdc.mint(address(strategy), 200e6);
        vm.prank(keeper);
        (uint256 whypeSent, uint256 keeperPaid) = strategy.sweepProfits();
        // $200 / $50 = 4 WHYPE (minus 0.3% swap fee and 0.5% keeper bounty)
        assertGt(whypeSent, 3.9e18);
        assertGt(keeperPaid, 0);
        assertEq(whype.balanceOf(keeper), keeperPaid);

        // Alice streams and claims real unlevered WHYPE while her principal stays 100% intact!
        vm.warp(block.timestamp + 3 days);
        vm.prank(alice);
        uint256 aliceWhype = vault.claim();
        assertGt(aliceWhype, 3.3e18);
        assertEq(whype.balanceOf(alice), aliceWhype);
    }

    function test_sweepProfitsBlocksOracleSandwichInRatchetToSpotMode() public {
        usdc.mint(address(strategy), 200e6);
        pool.setSwapSkewBps(500); // 5% worse than HyperCore oracle (> 1% maxSlippageBps)
        vm.prank(keeper);
        vm.expectRevert();
        strategy.sweepProfits();
    }

    function test_liquidationResetLeavesPrincipalUntouchedAndReopensFresh() public {
        // Simulate liquidation: equity = 0, ntlPos = 0
        MockMarginSummaryPrecompile(HyperCorePrecompiles.ACCOUNT_MARGIN_SUMMARY)
            .setSummary(address(lane), 0, 0, 0, 0);

        // Alice's principal in IndexYieldVault is 100% intact
        assertEq(vault.principalShares(), 10_000e18);

        // Fresh index growth cleanly re-opens a new 3x position without any stuck state
        pool.setGrowthIndex(1.05e18);
        vm.prank(keeper);
        vault.harvest("");

        MockCoreWriter writer = MockCoreWriter(CoreWriterLib.CORE_WRITER);
        assertEq(writer.actionCount(), 2);
        assertEq(writer.actionAt(1).actionId, CoreWriterLib.ACTION_LIMIT_ORDER);
    }

    function test_usdcModeAndShortDirection() public {
        (CoreWriterPerpLane sLane, PerpRatchetStrategy sStrat, IndexYieldVault sVault) =
            _deployStack(address(usdc), false);

        pool.setGrowthIndex(1.1e18);
        vm.prank(keeper);
        sVault.harvest("");

        MockCoreWriter writer = MockCoreWriter(CoreWriterLib.CORE_WRITER);
        // Short opens with isBuy == false, limitPx = $50 * 0.99 = $49.50
        (, bool isBuy, uint64 limPx,, bool reduceOnly,,) = abi.decode(
            writer.actionAt(1).payload, (uint32, bool, uint64, uint64, bool, uint8, uint128)
        );
        assertFalse(isBuy);
        assertEq(limPx, 49_50000000);
        assertFalse(reduceOnly);
        assertEq(sLane.perpAccount(), address(sLane));

        // Direct USDC profit sweep streams USDC directly into vault
        usdc.mint(address(sStrat), 500e6);
        vm.prank(keeper);
        (uint256 sent, uint256 paid) = sStrat.sweepProfits();
        assertEq(paid, 2_500_000);
        assertEq(sent, 497_500_000);
        assertEq(sVault.rewardOwed(), sent);
    }

    function testFuzz_planActionNeverIncreasesLeverageDuringDrawdown(
        uint64 equity,
        uint64 ntlPos,
        uint64 newMargin
    ) public {
        uint256 eq = bound(uint256(equity), 1e6, 10_000_000e6);
        uint256 ntl = bound(uint256(ntlPos), eq * 40_001 / 10_000, eq * 150_000 / 10_000);
        uint256 addM = bound(uint256(newMargin), 0, 1_000_000e6);
        if (ntl > type(uint64).max) ntl = type(uint64).max;

        MockMarginSummaryPrecompile(HyperCorePrecompiles.ACCOUNT_MARGIN_SUMMARY)
            .setSummary(
                address(lane), int64(uint64(eq)), uint64(eq / 2), uint64(ntl), int64(uint64(eq))
            );

        PerpRatchetStrategy.Plan memory plan = strategy.planAction(addM);
        assertTrue(plan.kind != PerpRatchetStrategy.ActionKind.OPEN_OR_SCALE_IN);
        assertTrue(plan.kind != PerpRatchetStrategy.ActionKind.PROFIT_WITHDRAW);
        assertTrue(plan.kind != PerpRatchetStrategy.ActionKind.PROFIT_TRIM);
    }

    /// @notice Proves `PerpRatchetStrategy` runs cleanly on any non-Elysium EVM chain using
    /// `ChainlinkOracle` + a generic EVM `IPerpExecutionLane`, with zero precompiles present.
    function test_perpRatchetRunsOnGenericEvmChainWithoutPrecompiles() public {
        MockEvmPerpLane evmLane = new MockEvmPerpLane(50e18, 50e18);
        ChainlinkOracle evmOracle = new ChainlinkOracle(curator);
        vm.startPrank(curator);
        evmOracle.setFixedFeed(address(usdc), 1e18);
        evmOracle.setFixedFeed(address(whype), 50e18);
        vm.stopPrank();

        PerpRatchetStrategy.RatchetConfig memory cfg = PerpRatchetStrategy.RatchetConfig({
            indexPool: address(pool),
            oracle: evmOracle,
            maxSlippageBps: 100,
            curator: curator,
            lane: evmLane,
            fundingToken: address(usdc),
            rewardToken: address(usdc),
            spotSwapPool: address(0),
            perpAsset: 1,
            isLong: true,
            minLeverageBps: 25_000,
            targetLeverageBps: 30_000,
            maxLeverageBps: 40_000,
            emergencyLeverageBps: 60_000,
            profitSkimBps: 10_000,
            maxBasisBps: 100,
            maxOrderPremiumBps: 100,
            sweepBountyBps: 0,
            minOrderNotionalUsd6: 15e6,
            minSkimUsd6: 10e6,
            actionCooldown: 15
        });
        PerpRatchetStrategy evmStrat = new PerpRatchetStrategy(cfg);
        IndexYieldVault.Config memory vCfg = IndexYieldVault.Config({
            name: "EVM Generic Perp Ratchet",
            symbol: "evPERP",
            indexPool: address(pool),
            strategy: address(evmStrat),
            curator: curator,
            rewardPeriod: 1 days,
            feeBps: 0,
            keeperBountyBps: 0,
            minHarvestShares: 1e15
        });
        IndexYieldVault evmVault = IndexYieldVault(vaultFactory.createVault(vCfg));
        evmStrat.bindVault(address(evmVault));

        pool.transfer(curator, 1_000e18);
        vm.startPrank(curator);
        pool.approve(address(evmVault), 1_000e18);
        evmVault.seed(1_000e18, curator);
        vm.stopPrank();

        // Wipe all HyperCore precompile code to prove zero precompile dependency!
        vm.etch(HyperCorePrecompiles.ACCOUNT_MARGIN_SUMMARY, "");
        vm.etch(HyperCorePrecompiles.MARK_PX, "");
        vm.etch(HyperCorePrecompiles.ORACLE_PX, "");
        vm.etch(HyperCorePrecompiles.WITHDRAWABLE, "");
        vm.etch(CoreWriterLib.CORE_WRITER, "");

        pool.setGrowthIndex(1.1e18);
        evmVault.harvest("");
        assertGt(evmLane.totalDeposited(), 0);
        assertEq(evmLane.orderCount(), 1);
    }
}

/// @notice Minimal non-HyperCore EVM perpetual venue lane proving `PerpRatchetStrategy` needs no
/// Elysium precompiles on Robinhood Chain, Arbitrum, Base, etc.
contract MockEvmPerpLane is IPerpExecutionLane {
    uint256 public markWad;
    uint256 public oracleWad;
    uint256 public totalDeposited;
    uint256 public orderCount;

    constructor(uint256 markWad_, uint256 oracleWad_) {
        markWad = markWad_;
        oracleWad = oracleWad_;
    }

    function perpAccount() external view returns (address) {
        return address(this);
    }

    function marginState() external view returns (MarginState memory) {
        return MarginState({
            accountValueUsd6: int64(uint64(totalDeposited)),
            ntlPosUsd6: 0,
            withdrawableUsd6: uint64(totalDeposited)
        });
    }

    function prices(uint32) external view returns (PerpPrices memory) {
        return PerpPrices({ markPxWad: markWad, oraclePxWad: oracleWad });
    }

    function livePosition(uint32) external pure returns (PerpPosition memory) {
        return PerpPosition(0, 0, 0, 0, 0, true);
    }

    function quoteOrder(uint32, uint256 notionalUsd6, bool, uint16)
        external
        view
        returns (uint64 limitPx, uint64 sz)
    {
        limitPx = uint64(markWad / 1e10);
        sz = uint64((notionalUsd6 * 1e18) / markWad);
    }

    function depositMargin(address token, uint256 amount, uint64 usd6) external {
        (bool ok,) = token.call(
            abi.encodeWithSignature(
                "transferFrom(address,address,uint256)", msg.sender, address(this), amount
            )
        );
        require(ok);
        totalDeposited += usd6;
    }

    function submitOrder(PerpOrder calldata order) external returns (bytes32) {
        orderCount++;
        return keccak256(abi.encode(order.cloid, orderCount));
    }

    function withdrawMargin(uint64, address) external { }

    function claimWithdrawn(address, address) external pure returns (uint256) {
        return 0;
    }

    function moveSpot(uint64, bool) external { }
}
