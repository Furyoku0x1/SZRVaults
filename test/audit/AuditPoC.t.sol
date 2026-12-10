// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

// Audit regression tests. Each began as a proof of concept for the finding it names and now
// PASSES only while the fix holds. See docs/audit/2026-12-08-audit.md for each ID.

import { Test, Vm } from "forge-std/Test.sol";
import { CoreWriterLib } from "../../src/elysium/CoreWriterLib.sol";
import { CoreWriterPerpLane } from "../../src/elysium/CoreWriterPerpLane.sol";
import { HyperCorePrecompiles } from "../../src/elysium/HyperCorePrecompiles.sol";
import { IMorpho } from "../../src/interfaces/IMorpho.sol";
import { MorphoCollateralRepayer } from "../../src/lending/MorphoCollateralRepayer.sol";
import {
    IRepayerVaultFactory,
    MorphoVaultRepayer
} from "../../src/lending/MorphoVaultRepayer.sol";
import { BaseAccumulationStrategy } from "../../src/strategies/BaseAccumulationStrategy.sol";
import { BorroOptionsStrategy } from "../../src/strategies/BorroOptionsStrategy.sol";
import {
    CoreWriterAccumulationStrategy
} from "../../src/strategies/CoreWriterAccumulationStrategy.sol";
import { IndexYieldVault } from "../../src/vault/IndexYieldVault.sol";
import { PerpRatchetStrategy } from "../../src/strategies/PerpRatchetStrategy.sol";
import { BorroOptionsStrategyTest } from "../BorroOptionsStrategy.t.sol";
import { MorphoBorroTest } from "../MorphoBorro.t.sol";
import { PerpRatchetStrategyTest } from "../PerpRatchetStrategy.t.sol";
import { StrategiesTest } from "../Strategies.t.sol";
import { MockERC20 } from "../mocks/MockERC20.sol";
import {
    MockCoreWriter,
    MockL1BlockPrecompile,
    MockMarginSummaryPrecompile,
    MockWithdrawablePrecompile
} from "../mocks/MockHyperCorePrecompiles.sol";

contract OptionsAuditPoC is BorroOptionsStrategyTest {
    /// H-01: only the curator can spend the option budget.
    function test_H01_buyAskIsCuratorOnly() public {
        (BorroOptionsStrategy strat, IndexYieldVault v) =
            _deployOptionsVault(true, false, 10_200, 11_500, 500);
        _accrueOptionsYield();
        v.harvest("");
        uint256 budget = strat.optionBudgetUsdg();

        // The worst option the guardrails allow: 15% OTM, 1 day out, at the full premium cap.
        uint128 units = uint128(budget * 1e18 / 30e6);
        uint256 orderId = _postCallAsk(uint64(block.timestamp + 1 days), 690e8, units, 30e6);

        vm.prank(writer);
        vm.expectRevert(BorroOptionsStrategy.NotCurator.selector);
        strat.buyAsk(orderId, units);
        assertEq(strat.optionBudgetUsdg(), budget);
    }

    /// M-01: the budget never exceeds the USDG actually held.
    function test_M01_optionBudgetMatchesBalance() public {
        (BorroOptionsStrategy strat, IndexYieldVault v) =
            _deployOptionsVault(true, false, 10_200, 11_500, 500);
        _accrueOptionsYield();
        v.harvest("");
        // Pre-fix the second harvest counted this idle budget again as new proceeds.
        assertGt(strat.optionBudgetUsdg(), 0, "idle budget before the second harvest");
        _accrueOptionsYield();
        v.harvest("");
        assertEq(strat.optionBudgetUsdg(), usdg.balanceOf(address(strat)));
    }

    /// G-01: a series the strategy has no mandate for cannot be claimed through it.
    function test_G01_claimPayoutRejectsForeignSeries() public {
        (BorroOptionsStrategy strat,) = _deployOptionsVault(true, false, 10_200, 11_500, 500);
        uint64 expiry = uint64(block.timestamp + 7 days);
        _postPutAsk(expiry, 550e8, 1e18, 10e6); // creates a put series on a call strategy
        bytes32 putSeries = desk.seriesIdOf(address(spyFeed), expiry, 550e8, false);
        vm.expectRevert(BorroOptionsStrategy.InvalidOrder.selector);
        strat.claimPayout(putSeries, 0);
    }

    /// H-02: an idle quote balance no longer pads the oracle floor.
    function test_H02_oracleFloorIgnoresIdleBalance() public {
        (BorroOptionsStrategy strat, IndexYieldVault v) =
            _deployOptionsVault(true, false, 10_200, 11_500, 500);
        _accrueOptionsYield();
        v.harvest(""); // fair harvest leaves the budget idle in the strategy

        // A real SPY dump just past the 1% tolerance: its SPY fees are the vault's new yield,
        // and selling them into USDG now clears a little under the oracle.
        _skewPool(poolId, address(spy), address(usdg), 150);
        (uint256 spyIn, uint256 usdgIn) = _owedSpyUsdg(v);
        (, uint256 proceeds) = pools.quoteSwap(poolId, address(spy), address(usdg), spyIn, true);
        uint256 keep = 10_000 - strat.maxSlippageBps();
        uint256 spyUsd6 = oracle.valueUsd(address(spy), spyIn) / 1e12; // USDG is fixed at $1
        uint256 floor = spyUsd6 * keep / 10_000;
        assertLt(proceeds, floor, "fixed floor: swapped leg alone is short");

        // Pre-fix: the whole USDG balance (idle budget + new USDG fees) was counted on both
        // sides, so 1% of the idle budget absorbed the shortfall and the harvest went through.
        uint256 quoteHeld = usdg.balanceOf(address(strat)) + usdgIn;
        uint256 preFixFloor = (quoteHeld + spyUsd6) * keep / 10_000;
        assertGe(quoteHeld + proceeds, preFixFloor, "pre-fix floor would have passed");

        vm.expectRevert(
            abi.encodeWithSelector(
                BaseAccumulationStrategy.OracleSlippage.selector, proceeds, floor
            )
        );
        v.harvest("");
    }

    function _owedSpyUsdg(IndexYieldVault v)
        internal
        view
        returns (uint256 spyIn, uint256 usdgIn)
    {
        (address[] memory list, uint256[] memory owed) = v.harvestable();
        for (uint256 i; i < list.length; i++) {
            if (list[i] == address(spy)) spyIn = owed[i];
            if (list[i] == address(usdg)) usdgIn = owed[i];
        }
    }
}

/// Wrapped native token with the same storage layout as `MockERC20`, for `vm.etch`.
contract MockWrappedNative is MockERC20 {
    constructor() MockERC20("WHYPE", "WHYPE", 18) { }

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 amount) external {
        _burn(msg.sender, amount);
        (bool ok,) = msg.sender.call{ value: amount }("");
        require(ok);
    }
}

contract CoreAuditPoC is StrategiesTest {
    /// G-08: staking mode bridges native HYPE, not the wrapped ERC-20, and wraps what
    /// comes back so receipts can be redeemed.
    function test_G08_stakingBridgesNativeAndRedeemsWrapped() public {
        vm.etch(address(whype), address(new MockWrappedNative()).code);
        vm.deal(address(whype), 1_000_000 ether); // backing for the pool's WHYPE
        CoreWriterAccumulationStrategy.CoreConfig memory cfg =
            _coreConfig(CoreWriterAccumulationStrategy.CoreMode.STAKING_DELEGATE);
        cfg.fundingIsWrappedNative = true;
        CoreWriterAccumulationStrategy strat = new CoreWriterAccumulationStrategy(cfg);
        IndexYieldVault v = _seedVault(address(strat));

        _accrueMainYield();
        v.harvest("");
        assertGt(bridgeAddr.balance, 150 ether, "native value reached the bridge");
        assertEq(whype.balanceOf(bridgeAddr), 0, "no wrapped tokens sent");

        // The whole position comes back as native value; a holder redeems it as WHYPE.
        MockL1BlockPrecompile(HyperCorePrecompiles.L1_BLOCK_NUMBER).setBlockNum(200);
        vm.deal(address(strat), 100 ether);
        vm.warp(block.timestamp + 1 days);
        vm.startPrank(alice);
        uint256 receipts = v.claim();
        uint256 paid = strat.redeemReceipts(receipts, alice);
        vm.stopPrank();
        assertGt(paid, 50 ether);
        assertEq(whype.balanceOf(alice), paid);
        assertEq(address(strat).balance, 0, "native balance was wrapped");

        // The flag is refused where native value could not be priced as the settlement token.
        cfg = _coreConfig(CoreWriterAccumulationStrategy.CoreMode.VAULT_DEPOSIT);
        cfg.fundingIsWrappedNative = true;
        vm.expectRevert(CoreWriterAccumulationStrategy.InvalidModeConfig.selector);
        new CoreWriterAccumulationStrategy(cfg);
    }

    /// Vault mode: USDC sitting in the perp class mid-unwind still counts toward receipts.
    function test_vaultModeCountsPerpClassBalance() public {
        CoreWriterAccumulationStrategy strat =
            _deployCoreStrat(CoreWriterAccumulationStrategy.CoreMode.VAULT_DEPOSIT);
        MockWithdrawablePrecompile(HyperCorePrecompiles.WITHDRAWABLE)
            .setWithdrawable(address(strat), 500e6);
        assertEq(strat.liveCoreValueUsd(), 500e18);
    }

    /// H-03: settlement tokens waiting for redemption stay put through later harvests.
    function test_H03_settlementFundsSurviveNextHarvest() public {
        CoreWriterAccumulationStrategy strat =
            _deployCoreStrat(CoreWriterAccumulationStrategy.CoreMode.SPOT_ORDER);
        IndexYieldVault v = _seedVault(address(strat));
        _accrueMainYield();
        v.harvest("");

        // Nothing has been credited anywhere yet: there is no fair receipt price, so wait.
        _accruePoolFees(mainPoolId, 1, 30); // tiny new yield (~1% of the first, ~$90)
        vm.expectRevert(CoreWriterAccumulationStrategy.OrderInFlight.selector);
        v.harvest("");

        // The whole first harvest comes back as WHYPE at $50 for receipt holders.
        uint256 bridgedBefore = usdc.balanceOf(bridgeAddr);
        uint256 settled = bridgedBefore * 1e12 / 50;
        whype.mint(address(strat), settled);
        v.harvest("");

        assertEq(whype.balanceOf(address(strat)), settled, "settlement balance untouched");
        assertLt(usdc.balanceOf(bridgeAddr) - bridgedBefore, 200e6, "only new yield bridged");
    }

    /// H-04: every mode has a full path back to the EVM, ending in a spotSend to the bridge.
    function test_H04_unwindReachesTheBridgeInVaultAndStakingModes() public {
        MockCoreWriter writer = MockCoreWriter(CoreWriterLib.CORE_WRITER);
        CoreWriterAccumulationStrategy vaultStrat =
            _deployCoreStrat(CoreWriterAccumulationStrategy.CoreMode.VAULT_DEPOSIT);
        CoreWriterAccumulationStrategy stakeStrat =
            _deployCoreStrat(CoreWriterAccumulationStrategy.CoreMode.STAKING_DELEGATE);

        vm.startPrank(curator);
        vaultStrat.requestCoreWithdraw(100e6);
        vaultStrat.finalizeCoreWithdraw(100e6);
        vaultStrat.bridgeToEvm(100e8);
        stakeStrat.requestCoreWithdraw(100e8);
        stakeStrat.finalizeCoreWithdraw(100e8);
        stakeStrat.bridgeToEvm(100e8);
        vm.stopPrank();

        uint24[6] memory expected = [
            CoreWriterLib.ACTION_VAULT_TRANSFER,
            CoreWriterLib.ACTION_USD_CLASS_TRANSFER,
            CoreWriterLib.ACTION_SPOT_SEND,
            CoreWriterLib.ACTION_TOKEN_DELEGATE,
            CoreWriterLib.ACTION_STAKING_WITHDRAW,
            CoreWriterLib.ACTION_SPOT_SEND
        ];
        for (uint256 i; i < 6; i++) {
            assertEq(writer.actionAt(i).actionId, expected[i]);
        }
        (address dest,,) = abi.decode(writer.actionAt(2).payload, (address, uint64, uint64));
        assertEq(dest, bridgeAddr, "bridge is the only destination");
    }

    /// Vault H-01: a yield backlog can be harvested in pieces.
    function test_partialHarvestLeavesTheRest() public {
        CoreWriterAccumulationStrategy strat =
            _deployCoreStrat(CoreWriterAccumulationStrategy.CoreMode.SPOT_ORDER);
        IndexYieldVault v = _seedVault(address(strat));
        _accrueMainYield();
        (address[] memory list, uint256[] memory pending) = v.harvestable();
        uint256[] memory quarter = new uint256[](list.length);
        for (uint256 i; i < list.length; i++) {
            assertGt(pending[i], 0);
            quarter[i] = pending[i] / 4;
        }

        vm.recordLogs();
        v.harvest(quarter, "");
        uint256[] memory harvested = _harvestedAmounts(address(v));
        for (uint256 i; i < list.length; i++) {
            assertEq(harvested[i], pending[i] / 4, "only the requested piece left");
            // The rest stays in the vault; fees on the strategy's own swaps are not yet collected.
            assertEq(
                MockERC20(list[i]).balanceOf(address(v)),
                pending[i] - pending[i] / 4,
                "rest kept"
            );
        }
    }

    function _harvestedAmounts(address vault) internal returns (uint256[] memory amounts) {
        bytes32 topic = keccak256("Harvested(address,uint256[],uint256,uint256)");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != vault) continue;
            if (logs[i].topics[0] != topic) continue;
            (amounts,,) = abi.decode(logs[i].data, (uint256[], uint256, uint256));
            return amounts;
        }
        revert("no Harvested event");
    }
}

contract LaneAuditPoC is Test {
    event Transfer(address indexed from, address indexed to, uint256 amount);

    address internal constant BRIDGE = address(0x2000000000000000000000000000000000000000);

    function _makeLane(address writer) internal returns (CoreWriterPerpLane) {
        return new CoreWriterPerpLane(
            CoreWriterPerpLane.CoreLaneConfig({
                coreWriter: writer,
                coreBridgeTarget: BRIDGE,
                coreUsdcToken: 0,
                perpAsset: 0,
                perpPriceDecimals: 4,
                perpSzDecimals: 2,
                curator: address(this),
                positionTarget: address(0),
                withdrawableTarget: address(0),
                marginSummaryTarget: address(0),
                markPxTarget: address(0),
                oraclePxTarget: address(0)
            })
        );
    }

    /// H-06: margin is bridged with `from = lane`, the account HyperCore must credit.
    function test_H06_depositMarginCreditsTheLane() public {
        MockCoreWriter writer = new MockCoreWriter();
        CoreWriterPerpLane lane = _makeLane(address(writer));
        lane.bindStrategy(address(this));
        MockERC20 usdc = new MockERC20("USDC", "USDC", 6);
        usdc.mint(address(this), 100e6);
        usdc.approve(address(lane), 100e6);

        vm.expectEmit(true, true, false, true, address(usdc));
        emit Transfer(address(lane), BRIDGE, 100e6);
        lane.depositMargin(address(usdc), 100e6, 100e6);
        assertEq(lane.perpAccount(), address(lane));
    }

    /// H-05: margin bridged back to the lane can be claimed onward by the strategy.
    function test_H05_withdrawnMarginReachesTheStrategy() public {
        MockCoreWriter writer = new MockCoreWriter();
        CoreWriterPerpLane lane = _makeLane(address(writer));
        lane.bindStrategy(address(this));
        MockERC20 usdc = new MockERC20("USDC", "USDC", 6);

        assertEq(lane.claimWithdrawn(address(usdc), address(0xBEEF)), 0, "nothing yet");
        usdc.mint(address(lane), 100e6); // HyperCore credits the lane on the EVM
        assertEq(lane.claimWithdrawn(address(usdc), address(0xBEEF)), 100e6);
        assertEq(usdc.balanceOf(address(0xBEEF)), 100e6);

        vm.prank(address(0xBAD));
        vm.expectRevert();
        lane.claimWithdrawn(address(usdc), address(0xBAD));
    }

    /// M-03 / M-04: prices and sizes are rounded to HyperCore's tick and lot rules.
    function test_quantizeToHyperCoreTicks() public pure {
        // HYPE perp: szDecimals 2, so at most 4 price decimals and 5 significant figures.
        assertEq(CoreWriterLib.quantizePx(50_12345678, 2, 6, false), 50_12300000);
        assertEq(CoreWriterLib.quantizePx(50_12345678, 2, 6, true), 50_12400000);
        assertEq(CoreWriterLib.quantizePx(12345678, 2, 6, false), 12340000); // 0.1234
        assertEq(CoreWriterLib.quantizeSz(1_23456789, 2), 1_23000000);
        assertEq(CoreWriterLib.quantizeSz(999, 2), 0);
    }
}

contract FakeVault {
    address public outputToken;
    uint256 public balanceOf_;
    uint256 public toReport;

    constructor(address out) {
        outputToken = out;
    }

    function setReport(uint256 amount) external {
        toReport = amount;
    }

    function balanceOf(address) external view returns (uint256) {
        return balanceOf_;
    }

    function transferFrom(address, address, uint256 amount) external returns (bool) {
        balanceOf_ += amount;
        return true;
    }

    function claim() external view returns (uint256) {
        return toReport;
    }
}

contract RepayerAuditPoC is Test {
    /// M-02: a factory is mandatory, and rewards are credited by what arrived, not by what
    /// a vault claims to have paid.
    function test_M02_fakeVaultCannotDrainAccruedRewards() public {
        MockERC20 usdg = new MockERC20("USDG", "USDG", 6);
        vm.expectRevert(MorphoVaultRepayer.ZeroAddress.selector);
        new MorphoVaultRepayer(IMorpho(address(0x1234)), IRepayerVaultFactory(address(0)), "");

        // Even a vault the factory vouches for cannot inflate its reported claim.
        address factory = address(0xFAC);
        vm.mockCall(
            factory,
            abi.encodeWithSelector(IRepayerVaultFactory.isVault.selector),
            abi.encode(true)
        );
        MorphoVaultRepayer repayer =
            new MorphoVaultRepayer(IMorpho(address(0x1234)), IRepayerVaultFactory(factory), "");
        usdg.mint(address(repayer), 50_000e6);

        address attacker = address(0xBAD);
        FakeVault fake = new FakeVault(address(usdg));
        IMorpho.MarketParams memory mp;
        mp.loanToken = address(usdg);

        vm.startPrank(attacker);
        repayer.configure(address(fake), mp, attacker, address(0), 0);
        repayer.stake(address(fake), 1);
        fake.setReport(50_000e6);
        try repayer.withdrawAccrued(address(fake), attacker) { } catch { }
        vm.stopPrank();

        assertEq(usdg.balanceOf(attacker), 0);
        assertEq(usdg.balanceOf(address(repayer)), 50_000e6);
    }
}

contract CollateralAuditPoC is MorphoBorroTest {
    /// M-06: collateral added after the baseline has earned nothing and is not harvested.
    function test_M06_topUpIsNotHarvestedAsGrowth() public {
        IMorpho.MarketParams memory mp = IMorpho.MarketParams({
            loanToken: address(usdg),
            collateralToken: address(pool),
            oracle: address(oracle),
            irm: address(0x1111),
            lltv: 0.75e18
        });
        usdg.mint(address(this), 100_000e6);
        usdg.approve(address(morpho), 100_000e6);
        morpho.supply(mp, 100_000e6, 0, address(this), "");

        vm.startPrank(alice);
        pool.approve(address(morpho), 100_000e18);
        // Nothing posted yet: there is no baseline to take.
        vm.expectRevert(MorphoCollateralRepayer.ZeroCollateral.selector);
        colRepayer.configure(mp, oracle, 100, 50, 1e15, address(0));
        morpho.supplyCollateral(mp, 10_000e18, alice, "");
        morpho.borrow(mp, 2_000e6, 0, alice, alice);
        morpho.setAuthorization(address(colRepayer), true);
        colRepayer.configure(mp, oracle, 100, 50, 1e15, address(0));
        vm.stopPrank();

        pool.setGrowthIndex(1.1e18);
        uint256 beforeTopUp = colRepayer.harvestableCollateralShares(alice, mp);
        vm.prank(alice);
        morpho.supplyCollateral(mp, 90_000e18, alice, ""); // 10x the collateral, after the growth
        assertEq(colRepayer.harvestableCollateralShares(alice, mp), beforeTopUp);

        (uint256 withdrawn,,) = colRepayer.repayFromGrowth(alice, mp);
        assertEq(withdrawn, beforeTopUp);
    }
}

contract PerpAuditPoC is PerpRatchetStrategyTest {
    /// G-03: low leverage with no profit is undeployed margin; it is scaled in, not skimmed.
    function test_G03_undeployedMarginScalesInInsteadOfSkimming() public {
        _accruePerpYield();
        vault.harvest("");
        uint64 deposited = uint64(strategy.depositedUsd6());

        // The opening order only half filled: 1.5x leverage, equity equal to what was deposited.
        MockMarginSummaryPrecompile(HyperCorePrecompiles.ACCOUNT_MARGIN_SUMMARY)
            .setSummary(
                address(lane),
                int64(deposited),
                deposited / 2,
                deposited * 3 / 2,
                int64(deposited)
            );
        MockWithdrawablePrecompile(HyperCorePrecompiles.WITHDRAWABLE)
            .setWithdrawable(address(lane), deposited / 2);

        vm.warp(block.timestamp + 30);
        PerpRatchetStrategy.ActionKind kind = strategy.rebalance();
        assertEq(uint256(kind), uint256(PerpRatchetStrategy.ActionKind.OPEN_OR_SCALE_IN));
    }
}

