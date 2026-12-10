// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IMorpho } from "../src/interfaces/IMorpho.sol";
import { ISwapAdapter } from "../src/interfaces/ISwapAdapter.sol";
import { ERC8021Lib } from "../src/lending/ERC8021Lib.sol";
import { MorphoCollateralRepayer } from "../src/lending/MorphoCollateralRepayer.sol";
import {
    IRepayerVaultFactory,
    MorphoVaultRepayer
} from "../src/lending/MorphoVaultRepayer.sol";
import { ChainlinkOracle } from "../src/oracles/ChainlinkOracle.sol";
import { BaseAccumulationStrategy } from "../src/strategies/BaseAccumulationStrategy.sol";
import {
    IndexPoolAccumulationStrategy
} from "../src/strategies/IndexPoolAccumulationStrategy.sol";
import { MorphoVaultLendingStrategy } from "../src/strategies/MorphoVaultLendingStrategy.sol";
import { IndexYieldVault } from "../src/vault/IndexYieldVault.sol";
import { IndexYieldVaultFactory } from "../src/vault/IndexYieldVaultFactory.sol";
import { MockERC20 } from "./mocks/MockERC20.sol";
import { MockIndexPool, MockIndexPoolFactory } from "./mocks/MockIndexPool.sol";
import { MockChainlinkAggregator, MockMorpho, MockMorphoVault } from "./mocks/MockMorpho.sol";
import { PoolsWorld } from "./utils/PoolsWorld.sol";

/// @notice USDG ($1, 6 decimals), SPY ($600 Chainlink feed), the Chainlink oracle, Morpho and
/// the Borro lending vaults bUSDG / bSPY, shared by both halves below.
abstract contract MorphoWorld is Test {
    MockERC20 internal usdg;
    MockERC20 internal spy;
    MockChainlinkAggregator internal spyFeed;
    ChainlinkOracle internal oracle;

    MockMorpho internal morpho;
    MockMorphoVault internal bUsdg;
    MockMorphoVault internal bSpy;

    address internal curator = address(0xC0FFEE);
    address internal alice = address(0xA11CE);
    address internal bob = address(0xB0B);
    address internal keeper = address(0xBEEF);

    function _setUpMarkets() internal {
        usdg = new MockERC20("USDG", "USDG", 6);
        spy = new MockERC20("SPY", "SPY", 18);
        spyFeed = new MockChainlinkAggregator(8, 600e8); // $600 SPY

        oracle = new ChainlinkOracle(curator);
        vm.startPrank(curator);
        oracle.setFixedFeed(address(usdg), 1e18);
        oracle.setFeed(address(spy), address(spyFeed), 24 hours);
        vm.stopPrank();

        morpho = new MockMorpho();
        bUsdg = new MockMorphoVault(address(usdg), "Borro USDG", "bUSDG");
        bSpy = new MockMorphoVault(address(spy), "Borro SPY", "bSPY");
    }
}

/// @notice The oracle and the collateral repayer. `MorphoCollateralRepayer` (`src/lending`) is
/// not ported to the `IndexPools` singleton (spec S15): it reads `growthIndex()`, so these
/// tests stay on the old per-pool `MockIndexPool`. `audit/AuditPoC.t.sol` inherits this half.
contract MorphoBorroTest is MorphoWorld {
    using FixedPointMathLib for uint256;

    MockIndexPool internal pool;
    MockIndexPoolFactory internal poolFactory;
    MorphoCollateralRepayer internal colRepayer;

    function setUp() public {
        _setUpMarkets();

        address[] memory toks = new address[](2);
        toks[0] = address(usdg);
        toks[1] = address(spy);
        uint256[] memory wts = new uint256[](2);
        wts[0] = 0.5e18;
        wts[1] = 0.5e18;
        uint256[] memory bals = new uint256[](2);
        bals[0] = 3_000_000e6; // $3M USDG
        bals[1] = 5_000e18; // $3M SPY at $600

        pool = new MockIndexPool(toks, wts, bals, 1_000_000e18, 3e15);
        usdg.mint(address(pool), bals[0]);
        spy.mint(address(pool), bals[1]);
        pool.setRefPrice(address(usdg), 1e18);
        pool.setRefPrice(address(spy), 600e18);

        poolFactory = new MockIndexPoolFactory();
        poolFactory.registerPool(address(pool), true);
        colRepayer = new MorphoCollateralRepayer(morpho, poolFactory, "");

        pool.transfer(curator, 20_000e18);
        pool.transfer(alice, 100_000e18);
        pool.transfer(bob, 100_000e18);
    }

    function test_chainlinkOraclePricesQuotesAndStaleness() public {
        assertEq(oracle.priceUsd(address(usdg)), 1e18);
        assertEq(oracle.priceUsd(address(spy)), 600e18);
        assertEq(oracle.quoteOut(address(spy), 2e18, address(usdg)), 1_200e6);

        vm.warp(block.timestamp + 25 hours);
        vm.expectRevert(ChainlinkOracle.StalePrice.selector);
        oracle.priceUsd(address(spy));

        spyFeed.setAnswer(0, block.timestamp);
        vm.expectRevert(ChainlinkOracle.InvalidPrice.selector);
        oracle.priceUsd(address(spy));

        // ERC-4626 vault feed pricing (e.g. bSPY / lbcoreUSDG on Robinhood Chain / any EVM chain)
        spyFeed.setAnswer(600e8, block.timestamp);
        spy.mint(address(this), 100e18);
        spy.approve(address(bSpy), 100e18);
        uint256 bSpyShares = bSpy.deposit(100e18, address(this));
        // D-10: the feed carries a rate cap, and a cap below the live rate is refused.
        uint256 rate = bSpy.convertToAssets(1e18);
        vm.startPrank(curator);
        vm.expectRevert(
            abi.encodeWithSelector(ChainlinkOracle.RateAboveCap.selector, rate, rate - 1)
        );
        oracle.setVaultFeed(address(bSpy), rate - 1);
        oracle.setVaultFeed(address(bSpy), rate * 115 / 100);
        vm.stopPrank();
        uint256 valBefore = oracle.valueUsd(address(bSpy), bSpyShares);
        assertApproxEqRel(valBefore, 60_000e18, 0.001e18);

        // 10% lending interest accrues inside bSPY -> ERC-4626 position USD value rises ~10%
        spy.mint(address(bSpy), 10e18);
        uint256 valAfter = oracle.valueUsd(address(bSpy), bSpyShares);
        assertApproxEqRel(valAfter, 66_000e18, 0.001e18);

        // D-10: a donation that pushes the share rate past the cap stops the feed instead of
        // lowering the oracle floor of swaps that buy the share. The admin can raise the cap.
        spy.mint(address(bSpy), 10e18);
        vm.expectRevert();
        oracle.priceUsd(address(bSpy));
        vm.prank(curator);
        oracle.setVaultFeed(address(bSpy), rate * 125 / 100);
        assertApproxEqRel(oracle.valueUsd(address(bSpy), bSpyShares), 72_000e18, 0.001e18);
    }

    function test_collateralRepayerZeroWrapSelfRepaysAndPreservesInvariant() public {
        // Alice posts SZR IndexPool shares DIRECTLY as Morpho collateral and borrows $2,000 USDG
        IMorpho.MarketParams memory mp = IMorpho.MarketParams({
            loanToken: address(usdg),
            collateralToken: address(pool),
            oracle: address(oracle),
            irm: address(0x1111),
            lltv: 0.75e18
        });
        bytes32 id = keccak256(abi.encode(mp));
        usdg.mint(address(this), 100_000e6);
        usdg.approve(address(morpho), 100_000e6);
        morpho.supply(mp, 100_000e6, 0, address(this), "");

        vm.startPrank(alice);
        pool.approve(address(morpho), 10_000e18);
        morpho.supplyCollateral(mp, 10_000e18, alice, "");
        morpho.borrow(mp, 2_000e6, 0, alice, alice);
        morpho.setAuthorization(address(colRepayer), true);
        colRepayer.configure(mp, oracle, 100, 50, 1e15, address(bUsdg));
        vm.stopPrank();

        // Index pool grows 10% -> ~$5,454 yield shares withdrawn from collateral, repays full
        // $2,000 debt, and deposits ~$3,400 surplus into bUSDG!
        pool.setGrowthIndex(1.1e18);
        uint256 harvestable = colRepayer.harvestableCollateralShares(alice, mp);
        assertGt(harvestable, 900e18);

        vm.prank(keeper);
        (uint256 withdrawn, uint256 repaid, uint256 lent) =
            colRepayer.repayFromGrowth(alice, mp);

        (, uint128 remBorrow, uint128 remCollateral) = morpho.position(id, alice);
        assertEq(withdrawn, harvestable);
        assertEq(remBorrow, 0);
        assertGe(repaid, 2_000e6);
        assertGt(lent, 3_000e6);
        assertGt(bUsdg.balanceOf(alice), 0);
        // Collateral invariant preserved: remCollateral * 1.1 >= 10,000 * 1.0
        assertGe(uint256(remCollateral).mulWad(1.1e18), 10_000e18);

        // Rounding dip must NOT harvest anything
        pool.setGrowthIndex(1.09e18);
        vm.expectRevert(MorphoCollateralRepayer.NoGrowth.selector);
        colRepayer.repayFromGrowth(alice, mp);
    }

    function testFuzz_collateralRepayPreservesInvariantAndNeverOverpays(
        uint32 debtRaw,
        uint16 growthBps
    ) public {
        uint256 debt = bound(uint256(debtRaw), 10e6, 5_000e6);
        uint256 gBps = bound(uint256(growthBps), 50, 3_000);

        IMorpho.MarketParams memory mp = IMorpho.MarketParams({
            loanToken: address(usdg),
            collateralToken: address(pool),
            oracle: address(oracle),
            irm: address(0x2222),
            lltv: 0.75e18
        });
        bytes32 id = keccak256(abi.encode(mp));
        usdg.mint(address(this), 100_000e6);
        usdg.approve(address(morpho), 100_000e6);
        morpho.supply(mp, 100_000e6, 0, address(this), "");

        vm.startPrank(alice);
        pool.approve(address(morpho), 10_000e18);
        morpho.supplyCollateral(mp, 10_000e18, alice, "");
        morpho.borrow(mp, debt, 0, alice, alice);
        morpho.setAuthorization(address(colRepayer), true);
        colRepayer.configure(mp, oracle, 150, 0, 1e14, address(bUsdg));
        vm.stopPrank();

        uint256 nextIdx = 1e18 * (10_000 + gBps) / 10_000;
        pool.setGrowthIndex(nextIdx);
        colRepayer.repayFromGrowth(alice, mp);

        (,, uint128 remCol) = morpho.position(id, alice);
        assertGe(uint256(remCol).mulWad(nextIdx) + 10, 10_000e18);
        assertEq(usdg.balanceOf(address(colRepayer)), 0);
        assertEq(usdg.allowance(address(colRepayer), address(morpho)), 0);
    }
}

/// @notice The lending strategies and the vault repayer, on vaults over a real `IndexPools`
/// pool of USDG / SPY ($3M each, 1M shares). The vault's yield is the fees it collects; `_grow`
/// donates to the pool so a holder earns what the old growth index gave it.
contract MorphoLendingTest is MorphoWorld, PoolsWorld {
    uint256 internal id;
    ERC20 internal pool;
    IndexYieldVaultFactory internal vaultFactory;
    MorphoVaultRepayer internal vaultRepayer;

    // Sandwich skews (bps of the pool's USDG) measured against the 1% floor: the harvest's USDG
    // leg falls short of the oracle by 40 bps unskewed, 59 bps at 10 and 128 bps at 45.
    uint256 internal constant SKEW_INSIDE_BPS = 10;
    uint256 internal constant SKEW_OUTSIDE_BPS = 45;

    function setUp() public override {
        super.setUp();
        _setUpMarkets();

        address[] memory toks = new address[](2);
        toks[0] = address(usdg);
        toks[1] = address(spy);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 3_000_000e6; // $3M USDG
        amounts[1] = 5_000e18; // $3M SPY at $600
        // This contract trades and donates with the rest.
        usdg.mint(address(this), 1e30);
        spy.mint(address(this), 1e30);
        id = _startPoolOn(pools, toks, _equalWeights(2), amounts, 1_000_000e18);
        pool = _share(id);

        vaultFactory = new IndexYieldVaultFactory(pools);
        vaultRepayer =
            new MorphoVaultRepayer(morpho, IRepayerVaultFactory(address(vaultFactory)), "");

        pool.transfer(curator, 20_000e18);
        pool.transfer(alice, 100_000e18);
        pool.transfer(bob, 100_000e18);
    }

    function test_morphoVaultLendingStrategyCompoundsIntoBorroBusdg() public {
        MorphoVaultLendingStrategy strat = new MorphoVaultLendingStrategy(
            address(pool),
            oracle,
            100,
            bUsdg,
            address(0),
            address(0),
            ISwapAdapter(address(0)),
            "",
            ""
        );
        IndexYieldVault v = _createAndSeedVault(address(strat));

        // 10% index growth -> ~$5,454 harvested -> lent directly into Borro bUSDG
        _grow(1.1e18);
        vm.prank(keeper);
        (uint256 bUsdgMinted,) = v.harvest("");
        assertGt(bUsdgMinted, 0);
        assertEq(usdg.allowance(address(strat), address(bUsdg)), 0);

        // Simulate 10% lending interest earned inside Borro bUSDG while streaming!
        usdg.mint(address(bUsdg), usdg.balanceOf(address(bUsdg)) / 10);

        vm.warp(block.timestamp + 1 days);
        vm.prank(alice);
        uint256 aliceShares = v.claim();
        assertGt(aliceShares, 0);

        // Alice redeems her bUSDG and receives BOTH index yield + Borro lending interest!
        vm.prank(alice);
        uint256 usdgRedeemed = bUsdg.redeem(aliceShares, alice, alice);
        assertGt(usdgRedeemed, 5_300e6);
    }

    function test_morphoVaultLendingRespectsDepositCapAndOracleSlippage() public {
        MorphoVaultLendingStrategy strat = new MorphoVaultLendingStrategy(
            address(pool),
            oracle,
            100,
            bSpy,
            address(0),
            address(0),
            ISwapAdapter(address(0)),
            "",
            ""
        );
        IndexYieldVault v = _createAndSeedVault(address(strat));
        _grow(1.1e18);

        // Cap too low -> reverts DepositCapReached cleanly
        bSpy.setCap(1e18);
        vm.prank(keeper);
        vm.expectRevert();
        v.harvest("");

        // Raise cap. A real USDG -> SPY swap (SPY dear) leaving the harvest just inside the 1%
        // floor clears.
        bSpy.setCap(type(uint256).max);
        uint256 fair = vm.snapshotState();
        _skew(id, _indexOf(address(usdg)), _indexOf(address(spy)), SKEW_INSIDE_BPS);
        (uint256 actual, uint256 minimum, uint256 shortfall) = _usdgLegQuote(v);
        assertGe(shortfall, 50, "inside: >= 0.5x the limit");
        assertLe(shortfall, 80, "inside: <= 0.8x the limit");
        vm.prank(keeper);
        v.harvest("");
        assertGe(actual, minimum);

        // A sandwich pushing it just past the floor is refused at the exact oracle minimum.
        vm.revertToState(fair);
        _skew(id, _indexOf(address(usdg)), _indexOf(address(spy)), SKEW_OUTSIDE_BPS);
        (actual, minimum, shortfall) = _usdgLegQuote(v);
        assertGe(shortfall, 120, "outside: >= 1.2x the limit");
        assertLe(shortfall, 150, "outside: <= 1.5x the limit");
        vm.prank(keeper);
        vm.expectRevert(
            abi.encodeWithSelector(
                BaseAccumulationStrategy.OracleSlippage.selector, actual, minimum
            )
        );
        v.harvest("");

        // Fair pool -> harvests into bSPY!
        vm.revertToState(fair);
        vm.prank(keeper);
        (uint256 bSpyOut,) = v.harvest("");
        assertGt(bSpyOut, 0);
    }

    function test_vaultRepayerSelfRepaysAndOverflowsIntoBusdg() public {
        // Vault accumulates raw USDG
        IndexPoolAccumulationStrategy strat = new IndexPoolAccumulationStrategy(
            address(pool),
            oracle,
            100,
            address(usdg),
            address(0),
            address(0),
            ISwapAdapter(address(0)),
            ""
        );
        IndexYieldVault v = _createAndSeedVault(address(strat));

        // Open a $3,000 USDG loan for Alice on Morpho (collateral = bSPY)
        IMorpho.MarketParams memory mp = _setupMorphoLoan(alice, address(bSpy), 3_000e6);

        // Alice configures VaultRepayer with overflowVault = bUSDG and 1% keeper bounty
        vm.startPrank(alice);
        vaultRepayer.configure(address(v), mp, alice, address(bUsdg), 100);
        v.approve(address(vaultRepayer), v.balanceOf(alice));
        vaultRepayer.stake(address(v), v.balanceOf(alice));
        vm.stopPrank();

        // Index grows 10% -> ~$4,900 USDG accrues to Alice -> covers full $3,000 debt + overflow!
        _grow(1.1e18);
        vm.prank(keeper);
        v.harvest("");
        vm.warp(block.timestamp + 1 days);

        vm.prank(keeper);
        (uint256 repaid, uint256 overflowLent, uint256 returned) =
            vaultRepayer.repayFor(address(v), alice);

        bytes32 id = keccak256(abi.encode(mp));
        (, uint128 remainingShares,) = morpho.position(id, alice);
        assertEq(remainingShares, 0); // Exact full payoff with zero dust!
        assertGe(repaid, 3_000e6);
        assertGt(overflowLent, 1_500e6); // Surplus auto-deposited into bUSDG!
        assertEq(returned, 0);
        assertGt(bUsdg.balanceOf(alice), 0);
        assertGt(usdg.balanceOf(keeper), 0);

        // Alice can unstake 100% of her IndexYieldVault principal shares at any time
        uint256 staked = vaultRepayer.positionOf(address(v), alice).staked;
        vm.prank(alice);
        vaultRepayer.unstake(address(v), staked, alice);
        assertEq(v.balanceOf(alice), staked);
    }

    function test_vaultRepayerComposesWithMorphoLendingVaultShares() public {
        // Vault accumulates yield-bearing bUSDG directly!
        MorphoVaultLendingStrategy strat = new MorphoVaultLendingStrategy(
            address(pool),
            oracle,
            100,
            bUsdg,
            address(0),
            address(0),
            ISwapAdapter(address(0)),
            "",
            ""
        );
        IndexYieldVault v = _createAndSeedVault(address(strat));

        IMorpho.MarketParams memory mp = _setupMorphoLoan(alice, address(bSpy), 2_000e6);

        vm.startPrank(alice);
        vaultRepayer.configure(address(v), mp, alice, address(bUsdg), 50);
        v.approve(address(vaultRepayer), v.balanceOf(alice));
        vaultRepayer.stake(address(v), v.balanceOf(alice));
        vm.stopPrank();

        _grow(1.1e18);
        vm.prank(keeper);
        v.harvest("");
        vm.warp(block.timestamp + 1 days);

        // Repayer redeems ONLY enough bUSDG to clear the $2,000 debt and keeps the rest as bUSDG!
        vm.prank(keeper);
        (uint256 repaid,,) = vaultRepayer.repayFor(address(v), alice);
        bytes32 id = keccak256(abi.encode(mp));
        (, uint128 remainingShares,) = morpho.position(id, alice);

        assertEq(remainingShares, 0);
        assertGe(repaid, 2_000e6);
        assertGt(bUsdg.balanceOf(alice), 0); // Remaining yield stays as bUSDG shares!
    }

    function test_longbowERC8021BuilderSuffixAppendedOnDepositAndRepay() public {
        // Exact official Longbow vector: "ABC1234" -> 0x4142433132333407018021...8021
        bytes memory expected = hex"41424331323334070180218021802180218021802180218021";
        MorphoVaultLendingStrategy strat = new MorphoVaultLendingStrategy(
            address(pool),
            oracle,
            100,
            bUsdg,
            address(0),
            address(0),
            ISwapAdapter(address(0)),
            "",
            "ABC1234"
        );
        assertEq(strat.builderSuffix(), expected);

        IndexYieldVault v = _createAndSeedVault(address(strat));
        _grow(1.1e18);
        vm.prank(keeper);
        v.harvest("");
        _assertEndsWith(bUsdg.lastDepositCalldata(), expected);

        // Repayer with Longbow builder code appends ERC-8021 to BOTH Morpho repay & overflow vault
        MorphoVaultRepayer lbRepayer = new MorphoVaultRepayer(
            morpho, IRepayerVaultFactory(address(vaultFactory)), "ABC1234"
        );
        IndexPoolAccumulationStrategy rawStrat = new IndexPoolAccumulationStrategy(
            address(pool),
            oracle,
            100,
            address(usdg),
            address(0),
            address(0),
            ISwapAdapter(address(0)),
            ""
        );
        IndexYieldVault rawVault = _createAndSeedVault(address(rawStrat));
        IMorpho.MarketParams memory mp = _setupMorphoLoan(bob, address(bSpy), 1_500e6);

        vm.startPrank(bob);
        pool.approve(address(rawVault), 9_000e18);
        uint256 bShares = rawVault.deposit(9_000e18, bob);
        lbRepayer.configure(address(rawVault), mp, bob, address(bUsdg), 0);
        rawVault.approve(address(lbRepayer), bShares);
        lbRepayer.stake(address(rawVault), bShares);
        vm.stopPrank();

        _grow(1.21e18);
        rawVault.harvest("");
        vm.warp(block.timestamp + 1 days);
        lbRepayer.repayFor(address(rawVault), bob);

        _assertEndsWith(morpho.lastRepayCalldata(), expected);
        _assertEndsWith(bUsdg.lastDepositCalldata(), expected);

        // Invalid builder code lengths / characters revert cleanly
        vm.expectRevert(ERC8021Lib.InvalidBuilderCode.selector);
        new MorphoVaultRepayer(morpho, IRepayerVaultFactory(address(vaultFactory)), "AB");
        vm.expectRevert(ERC8021Lib.InvalidBuilderCode.selector);
        new MorphoVaultRepayer(morpho, IRepayerVaultFactory(address(vaultFactory)), "BAD CODE!");
    }

    function test_vaultRepayerHandlesPartialAndFullLendingVaultIlliquidity() public {
        MorphoVaultLendingStrategy strat = new MorphoVaultLendingStrategy(
            address(pool),
            oracle,
            100,
            bUsdg,
            address(0),
            address(0),
            ISwapAdapter(address(0)),
            "",
            ""
        );
        IndexYieldVault v = _createAndSeedVault(address(strat));
        IMorpho.MarketParams memory mp = _setupMorphoLoan(alice, address(bSpy), 2_000e6);

        vm.startPrank(alice);
        vaultRepayer.configure(address(v), mp, alice, address(bUsdg), 100);
        v.approve(address(vaultRepayer), v.balanceOf(alice));
        vaultRepayer.stake(address(v), v.balanceOf(alice));
        vm.stopPrank();

        _grow(1.1e18);
        vm.prank(keeper);
        v.harvest("");
        vm.warp(block.timestamp + 1 days);

        // 1. Lending vault hits 100% utilization (0 liquid): repayFor reverts cleanly without
        // paying bounty, while principal unstake and raw share claims remain available.
        bUsdg.setLiquidLimit(0);
        vm.prank(keeper);
        vm.expectRevert(MorphoVaultRepayer.LendingVaultIlliquid.selector);
        vaultRepayer.repayFor(address(v), alice);
        assertEq(bUsdg.balanceOf(keeper), 0);

        // 2. Partial liquidity ($800 liquid, ERC-4626 maxRedeem reported): auto-clamps to $800,
        // repays ~$800 immediately, and keeps remaining shares safely in `pos.accrued`!
        bUsdg.setLiquidLimit(800e6);
        vm.prank(keeper);
        (uint256 repaid1,,) = vaultRepayer.repayFor(address(v), alice);
        assertApproxEqAbs(repaid1, 800e6, 2e6);
        assertGt(vaultRepayer.positionOf(address(v), alice).accrued, 0);

        // 3. Morpho Vault V2 `maxRedeem() == 0` quirk + $500 liquid: keeper passes explicit chunk!
        bUsdg.setReportZeroMaxRedeem(true);
        bUsdg.setLiquidLimit(500e6);
        uint256 chunkShares = bUsdg.previewDeposit(450e6);
        // D-13: a chunk worth less than one loan-token unit reverts instead of burning shares.
        uint256 dustShares = bUsdg.previewDeposit(1) - 1;
        if (dustShares != 0) {
            vm.prank(keeper);
            vm.expectRevert(MorphoVaultRepayer.RedeemedNothing.selector);
            vaultRepayer.repayFor(address(v), alice, dustShares);
        }
        vm.prank(keeper);
        (uint256 repaid2,,) = vaultRepayer.repayFor(address(v), alice, chunkShares);
        assertApproxEqAbs(repaid2, 450e6, 2e6);

        // 4. Full liquidity returns: remaining debt clears to 0 and surplus returns to Alice!
        bUsdg.setLiquidLimit(type(uint256).max);
        vm.prank(keeper);
        (uint256 repaid3,,) = vaultRepayer.repayFor(address(v), alice);
        (, uint128 remShares,) = morpho.position(keccak256(abi.encode(mp)), alice);
        assertEq(remShares, 0);
        assertGt(repaid3, 700e6);
        assertGt(bUsdg.balanceOf(alice), 0);
    }

    /// What the old `setGrowthIndex(growth)` gave a holder: `1 - 1 / growth` of its shares'
    /// value, now paid as fees. Donates that fraction of the pool's value (grossed up for the
    /// singleton's 30% donation cut), in both tokens, and lets the 24-hour release run out.
    /// The SPY feed is refreshed after the wait.
    function _grow(uint256 growth) internal {
        uint256 fraction = 1e18 - uint256(1e36) / growth;
        address[] memory list = pools.tokens(id);
        uint256[] memory bals = pools.balances(id);
        for (uint256 i; i < list.length; i++) {
            admin.donate(id, list[i], bals[i] * fraction / 0.7e18);
        }
        vm.warp(block.timestamp + 1 days);
        spyFeed.setAnswer(600e8, block.timestamp);
    }

    /// @dev The harvest's one swapped leg (USDG -> SPY; the SPY leg is lent as is): its output,
    /// the 1% oracle floor, and the shortfall to the oracle in bps.
    function _usdgLegQuote(IndexYieldVault v)
        internal
        view
        returns (uint256 actual, uint256 minimum, uint256 shortfallBps)
    {
        (, uint256[] memory amounts) = v.harvestable();
        uint256 usdgIn = amounts[_indexOf(address(usdg))];
        (, actual) = pools.quoteSwap(id, address(usdg), address(spy), usdgIn, true);
        uint256 expected =
            oracle.valueUsd(address(usdg), usdgIn) * 1e18 / oracle.priceUsd(address(spy));
        minimum = expected * 9_900 / 10_000;
        shortfallBps = 10_000 - actual * 10_000 / expected;
    }

    function _indexOf(address token) internal view returns (uint256) {
        address[] memory list = pools.tokens(id);
        return list[0] == token ? 0 : 1;
    }

    function _assertEndsWith(bytes memory full, bytes memory suffix) internal pure {
        assertGe(full.length, suffix.length);
        uint256 start = full.length - suffix.length;
        for (uint256 i; i < suffix.length; i++) {
            assertEq(full[start + i], suffix[i]);
        }
    }

    function _createAndSeedVault(address strat) internal returns (IndexYieldVault v) {
        IndexYieldVault.Config memory cfg = IndexYieldVault.Config({
            name: "Borro Yield Vault",
            symbol: "byIDX",
            indexPool: address(pool),
            strategy: strat,
            curator: curator,
            rewardPeriod: 1 days,
            feeBps: 0,
            keeperBountyBps: 0,
            minHarvestShares: 1e14
        });
        v = IndexYieldVault(vaultFactory.createVault(cfg));
        MorphoVaultLendingStrategy(strat).bindVault(address(v));

        vm.startPrank(curator);
        pool.approve(address(v), 1_000e18);
        v.seed(1_000e18, curator);
        vm.stopPrank();

        vm.startPrank(alice);
        pool.approve(address(v), 9_000e18);
        v.deposit(9_000e18, alice);
        vm.stopPrank();
    }

    function _setupMorphoLoan(address borrower, address colTok, uint256 debt)
        internal
        returns (IMorpho.MarketParams memory mp)
    {
        mp = IMorpho.MarketParams({
            loanToken: address(usdg),
            collateralToken: colTok,
            oracle: address(oracle),
            irm: address(0x1111),
            lltv: 0.625e18
        });
        usdg.mint(address(this), 100_000e6);
        usdg.approve(address(morpho), 100_000e6);
        morpho.supply(mp, 100_000e6, 0, address(this), "");

        // Give borrower collateral and borrow `debt`
        spy.mint(borrower, 50e18);
        vm.startPrank(borrower);
        spy.approve(address(bSpy), 50e18);
        uint256 bShares = bSpy.deposit(50e18, borrower);
        bSpy.approve(address(morpho), bShares);
        morpho.supplyCollateral(mp, bShares, borrower, "");
        morpho.borrow(mp, debt, 0, borrower, borrower);
        vm.stopPrank();
    }
}
