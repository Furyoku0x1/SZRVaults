// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { StdInvariant } from "forge-std/StdInvariant.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IndexYieldVault } from "../src/vault/IndexYieldVault.sol";
import { IndexYieldVaultFactory } from "../src/vault/IndexYieldVaultFactory.sol";
import { StubYieldStrategy } from "./IndexYieldVault.t.sol";
import { MockERC20 } from "./mocks/MockERC20.sol";
import { MockIndexPool, MockIndexPoolFactory } from "./mocks/MockIndexPool.sol";

contract VaultInvariantHandler is Test {
    MockIndexPool public pool;
    IndexYieldVault public vault;
    address[] public actors;
    uint256 public highestSeenBaseline;

    constructor(MockIndexPool pool_, IndexYieldVault vault_, address[] memory actors_) {
        pool = pool_;
        vault = vault_;
        actors = actors_;
        highestSeenBaseline = vault.lastGrowthIndex();
    }

    function deposit(uint256 actorSeed, uint256 rawAmount) external {
        address actor = actors[actorSeed % actors.length];
        uint256 bal = pool.balanceOf(actor);
        if (bal < 1e15) return;
        uint256 amount = bound(rawAmount, 1e15, bal);
        vm.startPrank(actor);
        pool.approve(address(vault), amount);
        vault.deposit(amount, actor);
        vm.stopPrank();
        _trackBaseline();
    }

    function redeem(uint256 actorSeed, uint256 rawShares) external {
        address actor = actors[actorSeed % actors.length];
        uint256 bal = vault.balanceOf(actor);
        if (bal == 0) return;
        uint256 shares = bound(rawShares, 1, bal);
        if (vault.previewRedeem(shares) == 0) return;
        vm.prank(actor);
        vault.redeem(shares, actor, actor);
        _trackBaseline();
    }

    function transferShares(uint256 fromSeed, uint256 toSeed, uint256 rawShares) external {
        address from = actors[fromSeed % actors.length];
        address to = actors[toSeed % actors.length];
        uint256 bal = vault.balanceOf(from);
        if (bal == 0) return;
        uint256 shares = bound(rawShares, 1, bal);
        vm.prank(from);
        vault.transfer(to, shares);
    }

    function growIndex(uint256 rawBps) external {
        uint256 bps = bound(rawBps, 1, 500);
        uint256 current = pool.growthIndex();
        uint256 next = current + current * bps / 10_000;
        if (next > 1e24) return;
        pool.setGrowthIndex(next);
    }

    function dipIndex(uint256 rawBps) external {
        uint256 bps = bound(rawBps, 1, 200);
        uint256 current = pool.growthIndex();
        uint256 next = current - current * bps / 10_000;
        if (next < 1e12) return;
        pool.setGrowthIndex(next);
    }

    function accrue() external {
        vault.accrue();
        _trackBaseline();
    }

    function harvest() external {
        if (vault.harvestableYieldShares() < vault.minHarvestShares()) return;
        if (vault.totalSupply() <= vault.DEAD_SHARES()) return;
        vault.harvest("");
        _trackBaseline();
    }

    function claim(uint256 actorSeed) external {
        address actor = actors[actorSeed % actors.length];
        vm.prank(actor);
        vault.claim();
    }

    function warpTime(uint256 rawSeconds) external {
        uint256 dt = bound(rawSeconds, 1, 4 days);
        vm.warp(block.timestamp + dt);
    }

    function _trackBaseline() internal {
        uint256 cur = vault.lastGrowthIndex();
        if (cur > highestSeenBaseline) highestSeenBaseline = cur;
    }
}

contract IndexYieldVaultInvariantTest is StdInvariant, Test {
    using FixedPointMathLib for uint256;

    MockERC20 internal tokA;
    MockERC20 internal tokB;
    MockERC20 internal rewardTok;
    MockIndexPool internal pool;
    IndexYieldVault internal vault;
    VaultInvariantHandler internal handler;

    function setUp() public {
        tokA = new MockERC20("A", "A", 18);
        tokB = new MockERC20("B", "B", 18);
        rewardTok = new MockERC20("R", "R", 18);

        address[] memory toks = new address[](2);
        toks[0] = address(tokA);
        toks[1] = address(tokB);
        uint256[] memory wts = new uint256[](2);
        wts[0] = 0.5e18;
        wts[1] = 0.5e18;
        uint256[] memory bals = new uint256[](2);
        bals[0] = 10_000_000e18;
        bals[1] = 10_000_000e18;
        pool = new MockIndexPool(toks, wts, bals, 10_000_000e18, 3e15);

        MockIndexPoolFactory poolFactory = new MockIndexPoolFactory();
        poolFactory.registerPool(address(pool), true);
        IndexYieldVaultFactory vaultFactory = new IndexYieldVaultFactory(poolFactory);

        StubYieldStrategy strat = new StubYieldStrategy(address(pool), address(rewardTok));
        address curator = address(0xC0FFEE);
        IndexYieldVault.Config memory cfg = IndexYieldVault.Config({
            name: "Invariant Vault",
            symbol: "ivIDX",
            indexPool: address(pool),
            strategy: address(strat),
            curator: curator,
            rewardPeriod: 3 days,
            feeBps: 500,
            keeperBountyBps: 100,
            minHarvestShares: 1e14
        });
        vault = IndexYieldVault(vaultFactory.createVault(cfg));
        strat.bindVault(address(vault));

        pool.transfer(curator, 100_000e18);
        vm.startPrank(curator);
        pool.approve(address(vault), 10_000e18);
        vault.seed(10_000e18, curator);
        vm.stopPrank();

        address[] memory actors = new address[](3);
        actors[0] = address(0xA11CE);
        actors[1] = address(0xB0B);
        actors[2] = address(0xCA5E);
        for (uint256 index; index < actors.length; index++) {
            pool.transfer(actors[index], 500_000e18);
        }

        handler = new VaultInvariantHandler(pool, vault, actors);
        targetContract(address(handler));
    }

    function invariant_indexShareSolvency() public view {
        assertGe(
            pool.balanceOf(address(vault)), vault.principalShares() + vault.pendingYieldShares()
        );
    }

    function invariant_rewardSolvency() public view {
        assertGe(rewardTok.balanceOf(address(vault)), vault.rewardOwed());
    }

    function invariant_highWaterMarkMonotonic() public view {
        assertGe(vault.lastGrowthIndex(), handler.highestSeenBaseline());
    }

    function invariant_principalInvariantPerVaultShareNeverShrinks() public view {
        uint256 supply = vault.totalSupply();
        uint256 principal = vault.principalShares();
        uint256 baseline = vault.lastGrowthIndex();
        // Seed started with 1 vault share = 1 index share at baseline 1e18 (invariant 1e18/share).
        // Rounding on accrual/deposits/redeems always favors the vault.
        uint256 invPerShare = principal.fullMulDiv(baseline, supply);
        assertGe(invPerShare + 1e6, 1e18);
    }
}
