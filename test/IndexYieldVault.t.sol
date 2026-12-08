// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IYieldStrategy } from "../src/interfaces/IYieldStrategy.sol";
import { IndexYieldVault } from "../src/vault/IndexYieldVault.sol";
import { IndexYieldVaultFactory } from "../src/vault/IndexYieldVaultFactory.sol";
import { MockERC20 } from "./mocks/MockERC20.sol";
import { MockIndexPool, MockIndexPoolFactory } from "./mocks/MockIndexPool.sol";

/// @notice Minimal deterministic strategy for testing `IndexYieldVault` accounting in isolation.
contract StubYieldStrategy is IYieldStrategy {
    address public immutable indexPool;
    address public immutable outputToken;
    address public vault;
    /// Multiplier in WAD: output minted = yieldShares * rateWad / 1e18.
    uint256 public rateWad = 1e18;
    bool public shouldRevert;

    constructor(address indexPool_, address outputToken_) {
        indexPool = indexPool_;
        outputToken = outputToken_;
    }

    function bindVault(address vault_) external {
        vault = vault_;
    }

    function setRate(uint256 rateWad_) external {
        rateWad = rateWad_;
    }

    function setShouldRevert(bool flag) external {
        shouldRevert = flag;
    }

    function executeHarvest(uint256 yieldShares, bytes calldata)
        external
        returns (uint256 outputAmount)
    {
        if (shouldRevert) revert("broken");
        outputAmount = FixedPointMathLib.mulWad(yieldShares, rateWad);
        if (outputAmount != 0) {
            if (outputToken == indexPool) {
                MockIndexPool(indexPool).mintShares(vault, outputAmount);
            } else {
                MockERC20(outputToken).mint(vault, outputAmount);
            }
        }
    }
}

contract IndexYieldVaultTest is Test {
    using FixedPointMathLib for uint256;

    MockERC20 internal tokA;
    MockERC20 internal tokB;
    MockERC20 internal rewardTok;
    MockIndexPool internal pool;
    MockIndexPoolFactory internal poolFactory;
    IndexYieldVaultFactory internal vaultFactory;
    StubYieldStrategy internal strategy;
    IndexYieldVault internal vault;

    address internal curator = address(0xC0FFEE);
    address internal alice = address(0xA11CE);
    address internal bob = address(0xB0B);
    address internal keeper = address(0xBEEF);

    function setUp() public {
        tokA = new MockERC20("Token A", "TKA", 18);
        tokB = new MockERC20("Token B", "TKB", 18);
        rewardTok = new MockERC20("Reward", "RWD", 18);

        address[] memory toks = new address[](2);
        toks[0] = address(tokA);
        toks[1] = address(tokB);
        uint256[] memory wts = new uint256[](2);
        wts[0] = 0.5e18;
        wts[1] = 0.5e18;
        uint256[] memory bals = new uint256[](2);
        bals[0] = 1_000_000e18;
        bals[1] = 1_000_000e18;

        pool = new MockIndexPool(toks, wts, bals, 1_000_000e18, 3e15);
        tokA.mint(address(pool), 1_000_000e18);
        tokB.mint(address(pool), 1_000_000e18);

        poolFactory = new MockIndexPoolFactory();
        poolFactory.registerPool(address(pool), true);
        vaultFactory = new IndexYieldVaultFactory(poolFactory);

        strategy = new StubYieldStrategy(address(pool), address(rewardTok));

        IndexYieldVault.Config memory cfg = IndexYieldVault.Config({
            name: "SZR Yield Vault",
            symbol: "syIDX",
            indexPool: address(pool),
            strategy: address(strategy),
            curator: curator,
            rewardPeriod: 3 days,
            feeBps: 1_000, // 10%
            keeperBountyBps: 100, // 1%
            minHarvestShares: 1e15
        });

        vault = IndexYieldVault(vaultFactory.createVault(cfg));
        strategy.bindVault(address(vault));

        pool.transfer(curator, 10_000e18);
        pool.transfer(alice, 100_000e18);
        pool.transfer(bob, 100_000e18);

        vm.startPrank(curator);
        pool.approve(address(vault), type(uint256).max);
        vault.seed(1_000e18, curator);
        vm.stopPrank();
    }

    function test_factoryRejectsUnknownPool() public {
        address[] memory toks = new address[](2);
        toks[0] = address(tokA);
        toks[1] = address(tokB);
        uint256[] memory wts = new uint256[](2);
        wts[0] = 0.5e18;
        wts[1] = 0.5e18;
        uint256[] memory bals = new uint256[](2);
        bals[0] = 1e20;
        bals[1] = 1e20;
        MockIndexPool fakePool = new MockIndexPool(toks, wts, bals, 1e20, 3e15);
        StubYieldStrategy fakeStrat =
            new StubYieldStrategy(address(fakePool), address(rewardTok));

        IndexYieldVault.Config memory cfg = IndexYieldVault.Config({
            name: "Fake",
            symbol: "FAKE",
            indexPool: address(fakePool),
            strategy: address(fakeStrat),
            curator: curator,
            rewardPeriod: 3 days,
            feeBps: 0,
            keeperBountyBps: 0,
            minHarvestShares: 0
        });

        vm.expectRevert(IndexYieldVaultFactory.UnknownIndexPool.selector);
        vaultFactory.createVault(cfg);
    }

    function test_highWaterMarkYieldPreservesPrincipalInvariant() public {
        vm.startPrank(alice);
        pool.approve(address(vault), 9_000e18);
        uint256 aliceShares = vault.deposit(9_000e18, alice);
        vm.stopPrank();

        assertEq(vault.principalShares(), 10_000e18);
        uint256 initialInvariant = vault.principalShares().mulWad(pool.growthIndex());

        // Growth index rises 10% (1.0 -> 1.1)
        pool.setGrowthIndex(1.1e18);
        uint256 accrued = vault.accrue();

        uint256 expectedYield = uint256(10_000e18).fullMulDiv(0.1e18, 1.1e18);
        assertEq(accrued, expectedYield);
        assertEq(vault.pendingYieldShares(), expectedYield);
        assertEq(vault.lastGrowthIndex(), 1.1e18);

        // Remaining principal invariant must be >= initial invariant
        uint256 afterInvariant = vault.principalShares().mulWad(pool.growthIndex());
        assertGe(afterInvariant, initialInvariant);

        // Rounding dip & recovery must NOT leak any principal
        pool.setGrowthIndex(1.099e18);
        assertEq(vault.accrue(), 0);
        assertEq(vault.lastGrowthIndex(), 1.1e18);

        pool.setGrowthIndex(1.1e18);
        assertEq(vault.accrue(), 0);

        // Alice withdraws: gets exact pro-rata principal (preserving 9,000e18 invariant)
        vm.prank(alice);
        uint256 aliceOut = vault.redeem(aliceShares, alice, alice);
        assertGe(aliceOut.mulWad(1.1e18), 9_000e18 - 10);
    }

    function test_bobDepositAfterGrowthProtectsBobsPrincipal() public {
        vm.startPrank(alice);
        pool.approve(address(vault), 9_000e18);
        vault.deposit(9_000e18, alice);
        vm.stopPrank();

        // Growth rises 25% before Bob joins and before any harvest
        pool.setGrowthIndex(1.25e18);

        // Bob deposits 10,000 index shares (worth 12,500 invariant units)
        vm.startPrank(bob);
        pool.approve(address(vault), 10_000e18);
        uint256 bobShares = vault.deposit(10_000e18, bob);
        vm.stopPrank();

        // Harvest only harvests the pre-Bob growth (2,000 shares), never Bob's principal
        vm.prank(keeper);
        (uint256 harvested,,) = vault.harvest("");
        assertEq(harvested, 2_000e18);

        // Bob immediately redeems and gets his full 10,000 index shares back (within 1 wei)
        vm.prank(bob);
        uint256 bobOut = vault.redeem(bobShares, bob, bob);
        assertApproxEqAbs(bobOut, 10_000e18, 2);
    }

    function test_streamingBlocksFlashDepositAndSplitsProRata() public {
        vm.startPrank(alice);
        pool.approve(address(vault), 9_000e18);
        vault.deposit(9_000e18, alice);
        vm.stopPrank();

        pool.setGrowthIndex(1.1e18);
        vm.prank(keeper);
        (uint256 harvested, uint256 received, uint256 keeperPaid) = vault.harvest("");

        assertGt(harvested, 0);
        assertEq(keeperPaid, received * 100 / 10_000);
        assertEq(rewardTok.balanceOf(keeper), keeperPaid);

        uint256 netAfterKeeper = received - keeperPaid;
        uint256 expectedFee = netAfterKeeper * 1_000 / 10_000;
        assertEq(vault.feeOwed(), expectedFee);

        // Flash depositor Bob deposits right after harvest and withdraws in same timestamp -> 0
        vm.startPrank(bob);
        pool.approve(address(vault), 10_000e18);
        uint256 bobShares = vault.deposit(10_000e18, bob);
        vault.redeem(bobShares, bob, bob);
        assertEq(vault.claim(), 0);
        vm.stopPrank();

        // Advance full 3-day reward period -> Alice gets ~90% of streamed rewards, curator ~10%
        vm.warp(block.timestamp + 3 days);
        uint256 aliceEarned = vault.earned(alice);
        uint256 curatorEarned = vault.earned(curator);
        uint256 streamed = netAfterKeeper - expectedFee;
        assertApproxEqRel(aliceEarned, streamed * 9 / 10, 1e13);
        assertApproxEqRel(curatorEarned, streamed / 10, 1e13);

        vm.prank(alice);
        uint256 paid = vault.claim();
        assertEq(paid, aliceEarned);
        assertEq(rewardTok.balanceOf(alice), aliceEarned);

        vm.prank(curator);
        uint256 feePaid = vault.claimFee();
        assertEq(feePaid, expectedFee);
        assertEq(rewardTok.balanceOf(curator), expectedFee);
    }

    function test_shareTransferSettlesRewardsAndRedeemAndClaimWorks() public {
        vm.startPrank(alice);
        pool.approve(address(vault), 9_000e18);
        uint256 aliceShares = vault.deposit(9_000e18, alice);
        vm.stopPrank();

        pool.setGrowthIndex(1.2e18);
        vm.prank(keeper);
        vault.harvest("");

        // Halfway through stream, Alice transfers half her shares to Bob
        vm.warp(block.timestamp + 1.5 days);
        vm.prank(alice);
        vault.transfer(bob, aliceShares / 2);

        vm.warp(block.timestamp + 1.5 days);
        uint256 aliceEarned = vault.earned(alice);
        uint256 bobEarned = vault.earned(bob);

        // Alice held 100% of her share for first half and 50% for second half -> 3x Bob
        assertApproxEqRel(aliceEarned, bobEarned * 3, 1e13);

        vm.prank(bob);
        (uint256 assetsOut, uint256 rewardOut) = vault.redeemAndClaim(aliceShares / 2, bob);
        assertGt(assetsOut, 0);
        assertEq(rewardOut, bobEarned);
        assertEq(rewardTok.balanceOf(bob), bobEarned);
    }

    function test_withdrawalLivenessWhenPausedOrPoolUnreadableOrStrategyBroken() public {
        vm.startPrank(alice);
        pool.approve(address(vault), 5_000e18);
        uint256 shares = vault.deposit(5_000e18, alice);
        vm.stopPrank();

        vm.prank(curator);
        vault.setDepositsPaused(true);
        pool.setRevertGrowthIndex(true);
        strategy.setShouldRevert(true);

        // Deposits are blocked
        vm.startPrank(bob);
        pool.approve(address(vault), 1_000e18);
        vm.expectRevert(IndexYieldVault.DepositsPaused.selector);
        vault.deposit(1_000e18, bob);
        vm.stopPrank();

        // Alice can STILL withdraw 100% of her principal without error
        vm.prank(alice);
        uint256 out = vault.redeem(shares, alice, alice);
        assertEq(out, 5_000e18);
    }

    function test_lowPoolSupplySkipsAccrualToPreventCoarseLeak() public {
        // Burn almost all pool supply so it falls below MIN_POOL_SUPPLY (1e12)
        uint256 vaultBal = pool.balanceOf(address(vault));
        uint256 total = pool.totalSupply();
        pool.burnShares(address(this), total - vaultBal - 100_000e18 - 100_000e18 - 9_000e18);
        pool.burnShares(alice, 100_000e18);
        pool.burnShares(bob, 100_000e18);
        pool.burnShares(curator, 9_000e18);
        pool.burnShares(address(vault), vaultBal - 1e11);
        assertLt(pool.totalSupply(), vault.MIN_POOL_SUPPLY());

        pool.setGrowthIndex(2e18);
        assertEq(vault.accrue(), 0);
        assertEq(vault.lastGrowthIndex(), 1e18);
    }

    function test_outputTokenEqualsIndexPoolKeepsAccountingSeparate() public {
        StubYieldStrategy selfStrat = new StubYieldStrategy(address(pool), address(pool));
        IndexYieldVault.Config memory cfg = IndexYieldVault.Config({
            name: "Self Yield",
            symbol: "sIDX",
            indexPool: address(pool),
            strategy: address(selfStrat),
            curator: curator,
            rewardPeriod: 1 days,
            feeBps: 0,
            keeperBountyBps: 0,
            minHarvestShares: 0
        });
        IndexYieldVault selfVault = IndexYieldVault(vaultFactory.createVault(cfg));
        selfStrat.bindVault(address(selfVault));

        vm.startPrank(curator);
        pool.approve(address(selfVault), 1_000e18);
        selfVault.seed(1_000e18, curator);
        vm.stopPrank();

        pool.setGrowthIndex(1.1e18);
        vm.prank(keeper);
        (uint256 harvested, uint256 received,) = selfVault.harvest("");
        assertGt(harvested, 0);
        assertEq(received, harvested);

        vm.warp(block.timestamp + 1 days);
        uint256 beforeBal = pool.balanceOf(curator);
        vm.prank(curator);
        uint256 claimed = selfVault.claim();
        assertApproxEqRel(claimed, received, 1e12);
        assertEq(pool.balanceOf(curator), beforeBal + claimed);
        assertEq(
            pool.balanceOf(address(selfVault)),
            selfVault.principalShares() + selfVault.rewardOwed()
        );
    }

    function testFuzz_depositGrowWithdrawPreservesInvariant(
        uint96 depAlice,
        uint96 depBob,
        uint64 growthBps
    ) public {
        uint256 aIn = bound(uint256(depAlice), 1e15, 50_000e18);
        uint256 bIn = bound(uint256(depBob), 1e15, 50_000e18);
        uint256 gBps = bound(uint256(growthBps), 1, 5_000);

        vm.startPrank(alice);
        pool.approve(address(vault), aIn);
        uint256 aShares = vault.deposit(aIn, alice);
        vm.stopPrank();

        uint256 nextIndex = 1e18 * (10_000 + gBps) / 10_000;
        pool.setGrowthIndex(nextIndex);

        vm.startPrank(bob);
        pool.approve(address(vault), bIn);
        uint256 bShares = vault.deposit(bIn, bob);
        vm.stopPrank();

        // Bob's deposit occurred at nextIndex, so immediate redemption returns ~bIn
        vm.prank(bob);
        uint256 bOut = vault.redeem(bShares, bob, bob);
        assertLe(bOut, bIn);
        assertApproxEqAbs(bOut, bIn, 2);

        // Alice's deposit occurred at 1e18, so at nextIndex her invariant is preserved
        vm.prank(alice);
        uint256 aOut = vault.redeem(aShares, alice, alice);
        assertGe(aOut.mulWad(nextIndex) + 10, aIn);

        assertGe(
            pool.balanceOf(address(vault)), vault.principalShares() + vault.pendingYieldShares()
        );
    }
}
