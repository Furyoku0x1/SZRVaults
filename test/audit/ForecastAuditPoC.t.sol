// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

// Regression tests for the Forecast findings of the fb4dba8 audit. All run against the mock
// kernels in ForecastStrategies.t.sol, so they prove the strategy/lane logic, not real-kernel
// behaviour (the Base fork test covers the nonce scheme on the live kernels).

import { IForecastCommon } from "../../src/interfaces/IForecast.sol";
import { IForecastExecutionLane } from "../../src/interfaces/IForecastExecutionLane.sol";
import { ISwapAdapter } from "../../src/interfaces/ISwapAdapter.sol";
import { ForecastBaseLane } from "../../src/options/ForecastBaseLane.sol";
import {
    ForecastMultiDirectionalStrategy
} from "../../src/strategies/ForecastMultiDirectionalStrategy.sol";
import { ForecastSingleStrategy } from "../../src/strategies/ForecastSingleStrategy.sol";
import { IndexYieldVault } from "../../src/vault/IndexYieldVault.sol";
import { ForecastMultiStrategy } from "../../src/strategies/ForecastMultiStrategy.sol";
import {
    ForecastMultiStrategiesTest,
    ForecastStrategiesTest,
    MockForecastLongVolKernel
} from "../ForecastStrategies.t.sol";

// Split across two base suites only to stay under the test contract size limit.
contract ForecastAuditPoC is ForecastMultiStrategiesTest {
    /// D-07 fixed: a sale is revoked by digest, so the curator cannot burn a nonce a withdrawal
    /// needs. Withdrawals keep working before and after a real revoke.
    function test_D07_revokeCannotFreezeWithdrawals() public {
        (ForecastBaseLane lane, ForecastSingleStrategy strat, IndexYieldVault vault) =
            _deploySingle(3_600);
        _winAndCollect(strat, vault, 1_200e6);

        // The old attack passed a future nonce; a digest that was never approved is refused.
        bytes32 bogus = bytes32(lane.nextNonce() + 1);
        vm.startPrank(CURATOR);
        vm.expectRevert(ForecastBaseLane.UnknownSale.selector);
        strat.revokeInsideSale(bogus);

        (, bytes32 digest) = strat.approveInsideSale(CURATOR, 1e18, block.timestamp + 1 hours);
        strat.revokeInsideSale(digest);
        assertEq(lane.isValidSignature(digest, ""), bytes4(0xffffffff));
        vm.expectRevert(ForecastBaseLane.UnknownSale.selector);
        strat.revokeInsideSale(digest);
        vm.stopPrank();

        (uint256 toVault,) = strat.skimProfits();
        assertEq(toVault, 720e6);
    }

    /// D-08 fixed: the sale floor has a hard minimum and an approval cannot outlive seven days,
    /// so one approval no longer covers every future payout at any price.
    function test_D08_saleFloorAndDeadlineAreBounded() public {
        ForecastBaseLane lane = new ForecastBaseLane(address(usdc));
        ForecastSingleStrategy.SingleConfig memory cfg = _singleConfig(lane, 3_600);
        cfg.minSalePriceWad = 0.89e18;
        vm.expectRevert(ForecastSingleStrategy.InvalidParams.selector);
        new ForecastSingleStrategy(cfg);

        (, ForecastSingleStrategy strat,) = _deploySingle(3_600);
        vm.startPrank(CURATOR);
        vm.expectRevert(ForecastBaseLane.InvalidDeadline.selector);
        strat.approveInsideSale(CURATOR, 0.9e18, type(uint256).max);
        vm.expectRevert(ForecastBaseLane.InvalidDeadline.selector);
        strat.approveInsideSale(CURATOR, 0.9e18, block.timestamp + 7 days + 1);
        strat.approveInsideSale(CURATOR, 0.9e18, block.timestamp + 7 days);
        vm.stopPrank();
    }

    /// D-09 fixed: a lifetime the kernel rejects (market lmax is 86,400) fails at construction.
    function test_D09_constructorRejectsUnrollableTicket() public {
        ForecastBaseLane lane = new ForecastBaseLane(address(usdc));
        ForecastSingleStrategy.SingleConfig memory cfg = _singleConfig(lane, 100_000);
        vm.expectRevert(ForecastSingleStrategy.InvalidParams.selector);
        new ForecastSingleStrategy(cfg);
    }

    /// D-09 fixed: budget is no longer trapped. The curator can send it back, and it goes
    /// straight to the vault with no sweep bounty: it is untraded yield, not profit.
    function test_D09_curatorReturnsBudgetToVaultOnly() public {
        (ForecastBaseLane lane, ForecastSingleStrategy strat, IndexYieldVault vault) =
            _deploySingle(3_600);
        _accrueForecastYield();
        uint256 usdcFee = _earnedToken(poolId, address(vault), address(usdc));
        vault.harvest("");
        uint256 budget = strat.budgetUsdc();
        assertEq(usdc.balanceOf(address(vault)), usdcFee);

        vm.expectRevert(ForecastSingleStrategy.NotCurator.selector);
        strat.returnBudget(budget, "");
        vm.startPrank(CURATOR);
        vm.expectRevert(ForecastSingleStrategy.InsufficientBudget.selector);
        strat.returnBudget(budget + 1, "");
        strat.returnBudget(budget, "");
        vm.stopPrank();

        assertEq(strat.budgetUsdc(), 0);
        assertEq(k247.cashOf(address(lane)), 0);
        assertEq(usdc.balanceOf(address(strat)), 0);
        assertEq(usdc.balanceOf(CURATOR), 0, "no bounty on returned budget");
        assertEq(usdc.balanceOf(address(vault)) - usdcFee, budget);
    }

    function _winAndCollect(ForecastSingleStrategy strat, IndexYieldVault vault, uint256 payout)
        internal
    {
        _accrueForecastYield();
        vault.harvest("");
        (bytes32 longId,,) = strat.roll();
        k247.mockSettle(longId, payout);
        usdc.mint(address(this), 2_000e6);
        usdc.approve(address(k247), 2_000e6);
        k247.mockAddPaidIn(1, 2_000e6);
        strat.collectReceipt(strat.queueInside());
    }

    function _singleConfig(ForecastBaseLane lane, uint32 lifetime)
        internal
        view
        returns (ForecastSingleStrategy.SingleConfig memory)
    {
        return ForecastSingleStrategy.SingleConfig({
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
            lifetime: lifetime,
            band: 0,
            tradeFractionBps: 5_000,
            minTradeFeeUsdc: 10e6,
            maxTradeFeeUsdc: 5_000e6,
            profitSkimBps: 6_000,
            minSkimUsdc: 10e6,
            minSalePriceWad: 0.9e18,
            sweepBountyBps: 100,
            actionCooldown: 60
        });
    }

    function _deploySingle(uint32 lifetime)
        internal
        returns (ForecastBaseLane lane, ForecastSingleStrategy strat, IndexYieldVault vault)
    {
        lane = new ForecastBaseLane(address(usdc));
        strat = new ForecastSingleStrategy(_singleConfig(lane, lifetime));
        lane.bindStrategy(address(strat));
        // Same `bindVault` selector on every strategy, so the Multi seeding helper is reused.
        vault = _seedMultiVault(ForecastMultiStrategy(address(strat)));
    }
}

contract ForecastWeightsAuditPoC is ForecastStrategiesTest {
    /// D-11 fixed: each market has its own budget, split by weight at harvest. A keeper who only
    /// ever rolls the 40% market can spend that market's share and nothing more.
    function test_D11_rollingOneMarketSpendsOnlyItsShare() public {
        (, ForecastMultiDirectionalStrategy strat, IndexYieldVault vault) =
            _deployButterflyBasket();
        _accrueForecastYield();
        vault.harvest("");
        uint256 budget0 = strat.kernelBudget(address(kFly));
        uint256 ethShare = strat.marketBudget(1);
        // Per-market budgets add up to the harvest exactly; rounding dust goes to the last one.
        assertEq(strat.marketBudget(0) + ethShare, budget0);
        assertApproxEqAbs(ethShare, budget0 * 4_000 / 10_000, 1);

        uint256 spentOnEth;
        vm.startPrank(KEEPER);
        for (uint256 i; i < 12; i++) {
            if (strat.marketBudget(1) < strat.minTradeFeeUsdc()) break;
            (,, uint96 fee) = strat.rollMarket(1);
            spentOnEth += fee;
            vm.warp(block.timestamp + 30);
        }
        vm.stopPrank();

        assertLe(spentOnEth, ethShare);
        assertEq(strat.marketBudget(0), budget0 - ethShare); // the 60% share is untouched
    }

    /// D-11: the curator can still move budget between markets, and take it back out.
    function test_D11_curatorReallocatesAndReturnsMarketBudget() public {
        (, ForecastMultiDirectionalStrategy strat, IndexYieldVault vault) =
            _deployButterflyBasket();
        _accrueForecastYield();
        vault.harvest("");
        uint256 b0 = strat.marketBudget(0);
        uint256 b1 = strat.marketBudget(1);

        vm.startPrank(CURATOR);
        strat.reallocateBudget(0, 1, 100e6);
        assertEq(strat.marketBudget(0), b0 - 100e6);
        assertEq(strat.marketBudget(1), b1 + 100e6);
        vm.expectRevert(ForecastMultiDirectionalStrategy.InsufficientBudget.selector);
        strat.returnBudget(0, b0, "");
        strat.returnBudget(0, b0 - 100e6, "");
        vm.stopPrank();
        assertEq(usdc.balanceOf(address(strat)), 0);
        assertEq(strat.kernelBudget(address(kFly)), b1 + 100e6);
    }
}
