// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { StdInvariant } from "forge-std/StdInvariant.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { IIndexPools } from "../src/interfaces/IIndexPools.sol";
import { IndexYieldVault } from "../src/vault/IndexYieldVault.sol";
import { IndexYieldVaultFactory } from "../src/vault/IndexYieldVaultFactory.sol";
import { StubYieldStrategy } from "./IndexYieldVault.t.sol";
import { MockERC20 } from "./mocks/MockERC20.sol";
import { PoolsToken, PoolsWorld } from "./utils/PoolsWorld.sol";

/// @notice Drives a vault on the real singleton: deposits, mints, redeems, vault-share and
/// index-share transfers, real round-trip swaps, collects, harvests, claims, time, and pausing
/// fee token 0. Every input is bounded so nothing reverts (`fail_on_revert`); the one expected
/// revert (a strict deposit while a paused token is owed) is asserted with `expectRevert`.
contract VaultInvariantHandler is Test {
    bytes32 internal constant COLLECTED =
        keccak256("Collected(uint256,address,address,uint256)");

    IIndexPools public immutable pools;
    uint256 public immutable id;
    IndexYieldVault public immutable vault;
    ERC20 public immutable share;
    address[] public list;
    address[] public actors;
    bool public paused;
    /// Times an operation that must leave `earned(vault)` at zero (V2) did not.
    uint256 public v2Failures;
    /// Fee tokens the singleton paid the vault, from its `Collected` events (T1).
    mapping(address token => uint256) public collected;

    constructor(
        IIndexPools pools_,
        uint256 id_,
        IndexYieldVault vault_,
        address[] memory actors_
    ) {
        pools = pools_;
        id = id_;
        vault = vault_;
        share = ERC20(vault_.indexPool());
        list = pools_.tokens(id_);
        actors = actors_;
        for (uint256 i; i < list.length; i++) {
            PoolsToken(list[i]).mint(address(this), 1e40);
            PoolsToken(list[i]).approve(address(pools_), type(uint256).max);
        }
    }

    function deposit(uint256 actorSeed, uint256 rawAmount) external {
        address actor = _actor(actorSeed);
        uint256 bal = share.balanceOf(actor);
        if (bal == 0) return;
        uint256 amount = bound(rawAmount, 1, bal);
        if (_strictWouldFail()) {
            vm.startPrank(actor);
            share.approve(address(vault), amount);
            vm.expectRevert();
            vault.deposit(amount, actor);
            vm.stopPrank();
            return;
        }
        _collectOwn(actor);
        vm.recordLogs();
        vm.startPrank(actor);
        share.approve(address(vault), amount);
        vault.deposit(amount, actor);
        vm.stopPrank();
        _afterCollecting();
    }

    function mint(uint256 actorSeed, uint256 rawShares) external {
        address actor = _actor(actorSeed);
        uint256 bal = share.balanceOf(actor);
        if (bal == 0) return;
        uint256 shares = bound(rawShares, 1, bal);
        if (_strictWouldFail()) return;
        _collectOwn(actor);
        vm.recordLogs();
        vm.startPrank(actor);
        share.approve(address(vault), shares);
        vault.mint(shares, actor);
        vm.stopPrank();
        _afterCollecting();
    }

    function redeem(uint256 actorSeed, uint256 rawShares) external {
        address actor = _actor(actorSeed);
        uint256 bal = vault.balanceOf(actor);
        if (bal == 0) return;
        uint256 shares = bound(rawShares, 1, bal);
        if (_strictWouldFail()) return;
        vm.recordLogs();
        vm.prank(actor);
        vault.redeem(shares, actor, actor);
        _afterCollecting();
    }

    function transferVaultShares(uint256 fromSeed, uint256 toSeed, uint256 rawShares) external {
        address from = _actor(fromSeed);
        uint256 bal = vault.balanceOf(from);
        if (bal == 0) return;
        uint256 shares = bound(rawShares, 1, bal);
        vm.prank(from);
        vault.transfer(_actor(toSeed), shares);
    }

    /// Index shares between actors; one time in four into the vault (a donation of shares,
    /// which is not principal and brings its fees along).
    function transferIndexShares(uint256 fromSeed, uint256 toSeed, uint256 rawAmount) external {
        address from = _actor(fromSeed);
        uint256 bal = share.balanceOf(from);
        if (bal == 0) return;
        uint256 amount = bound(rawAmount, 1, bal);
        address to = toSeed % 4 == 3 ? address(vault) : _actor(toSeed);
        vm.prank(from);
        share.transfer(to, amount);
    }

    /// A real round trip on the pool: `bps` of one token's balance in, the proceeds back.
    function swap(uint256 direction, uint256 rawBps) external {
        if (paused) return;
        uint256 indexIn = direction % 2;
        uint256 bps = bound(rawBps, 1, 300);
        uint256 amount = pools.balances(id)[indexIn] * bps / 10_000;
        uint256 out = _swap(indexIn, amount);
        _swap(1 - indexIn, out);
    }

    function collectFees() external {
        if (_strictWouldFail()) return;
        vm.recordLogs();
        vault.collectFees();
        _afterCollecting();
    }

    function harvest() external {
        if (vault.totalSupply() <= vault.DEAD_SHARES()) return;
        if (_strictWouldFail()) return;
        uint256[] memory owed = pools.earned(id, address(vault));
        uint256[] memory maxAmounts = new uint256[](list.length);
        bool any;
        for (uint256 i; i < list.length; i++) {
            // A keeper skips a token that cannot move with a 0.
            if (paused) {
                if (i == 0) continue;
            }
            maxAmounts[i] = type(uint256).max;
            if (owed[i] + ERC20(list[i]).balanceOf(address(vault)) != 0) any = true;
        }
        if (!any) return;
        vm.recordLogs();
        vault.harvest(maxAmounts, "");
        _afterCollecting();
    }

    function claim(uint256 actorSeed) external {
        vm.prank(_actor(actorSeed));
        vault.claim();
        if (actorSeed % 4 == 0) vault.claimFee();
    }

    function warpTime(uint256 rawSeconds) external {
        vm.warp(block.timestamp + bound(rawSeconds, 1, 2 days));
    }

    function togglePause() external {
        paused = !paused;
        PoolsToken(list[0]).setMode(paused ? PoolsToken.Mode.Paused : PoolsToken.Mode.Normal);
    }

    /// While token 0 is paused, a collect fails only if the vault is owed some of it.
    function _strictWouldFail() internal view returns (bool) {
        if (!paused) return false;
        return pools.earned(id, address(vault))[0] != 0;
    }

    /// An actor collects its own fees before depositing (the UI's job, decision 4), so the
    /// deposit brings none in. Skips the paused token.
    function _collectOwn(address actor) internal {
        address[] memory honest = list;
        if (paused) {
            honest = new address[](1);
            honest[0] = list[1];
        }
        vm.prank(actor);
        pools.collect(id, honest);
    }

    /// Books the `Collected` events paid to the vault (T1) and checks V2 when no token is
    /// paused.
    function _afterCollecting() internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(pools)) continue;
            if (logs[i].topics[0] != COLLECTED) continue;
            if (address(uint160(uint256(logs[i].topics[2]))) != address(vault)) continue;
            address token = address(uint160(uint256(logs[i].topics[3])));
            collected[token] += abi.decode(logs[i].data, (uint256));
        }
        if (paused) return;
        uint256[] memory owed = pools.earned(id, address(vault));
        for (uint256 i; i < owed.length; i++) {
            if (owed[i] != 0) v2Failures++;
        }
    }

    function _swap(uint256 indexIn, uint256 amount) internal returns (uint256) {
        IIndexPools.Step[] memory steps = new IIndexPools.Step[](1);
        steps[0] = IIndexPools.Step({
            id: id,
            tokenIn: list[indexIn],
            tokenOut: list[1 - indexIn],
            amount: amount,
            exactIn: true,
            limit: 0
        });
        (, uint256[] memory amountsOut) = pools.swap(steps, address(this), type(uint256).max);
        return amountsOut[0];
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }
}

contract IndexYieldVaultInvariantTest is StdInvariant, PoolsWorld {
    uint256 internal id;
    address[] internal list;
    MockERC20 internal rewardTok;
    StubYieldStrategy internal strat;
    IndexYieldVault internal vault;
    VaultInvariantHandler internal handler;

    function setUp() public override {
        super.setUp();
        id = _pool(2);
        list = pools.tokens(id);
        ERC20 share = _share(id);
        rewardTok = new MockERC20("R", "R", 18);
        IndexYieldVaultFactory vaultFactory = new IndexYieldVaultFactory(pools);

        strat = new StubYieldStrategy(address(share), address(rewardTok));
        address curator = address(0xC0FFEE);
        IndexYieldVault.Config memory cfg = IndexYieldVault.Config({
            name: "Invariant Vault",
            symbol: "ivIDX",
            indexPool: address(share),
            strategy: address(strat),
            curator: curator,
            rewardPeriod: 3 days,
            feeBps: 500,
            keeperBountyBps: 100,
            minHarvestShares: 0
        });
        vault = IndexYieldVault(vaultFactory.createVault(cfg));
        strat.bindVault(address(vault));

        share.transfer(curator, 100_000e18);
        vm.startPrank(curator);
        share.approve(address(vault), 10_000e18);
        vault.seed(10_000e18, curator);
        vm.stopPrank();

        address[] memory actors = new address[](3);
        actors[0] = address(0xA11CE);
        actors[1] = address(0xB0B);
        actors[2] = address(0xCA5E);
        for (uint256 index; index < actors.length; index++) {
            share.transfer(actors[index], 200_000e18);
        }

        handler = new VaultInvariantHandler(pools, id, vault, actors);
        targetContract(address(handler));
    }

    /// V1, backing: the vault holds at least its principal in index shares.
    function invariant_indexShareSolvency() public view {
        assertGe(_share(id).balanceOf(address(vault)), vault.principalShares());
    }

    /// V1, 1:1: one vault share is one index share of principal for ever.
    function invariant_principalInvariantPerVaultShareNeverShrinks() public view {
        assertEq(vault.principalShares(), vault.totalSupply());
    }

    function invariant_V2_nothingEarnedAfterCollectingOps() public view {
        assertEq(handler.v2Failures(), 0);
    }

    function invariant_rewardSolvency() public view {
        assertGe(rewardTok.balanceOf(address(vault)), vault.rewardOwed());
    }

    function invariant_V6_noStrategyAllowance() public view {
        for (uint256 i; i < list.length; i++) {
            assertEq(ERC20(list[i]).allowance(address(vault), address(strat)), 0);
        }
    }

    /// T1: every fee token the vault collected went to the strategy or is still held.
    function invariant_T1_collectedIsHandedOverOrHeld() public view {
        for (uint256 i; i < list.length; i++) {
            assertEq(
                handler.collected(list[i]),
                strat.received(list[i]) + ERC20(list[i]).balanceOf(address(vault))
            );
        }
    }
}
