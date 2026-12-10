// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPoolsAux } from "szr/index/pools/IndexPoolsAux.sol";
import { IIndexPools } from "../src/interfaces/IIndexPools.sol";
import { IndexYieldVault } from "../src/vault/IndexYieldVault.sol";
import { IndexYieldVaultFactory } from "../src/vault/IndexYieldVaultFactory.sol";
import { IndexPoolZap, IZapVaultFactory } from "../src/zap/IndexPoolZap.sol";
import { StubYieldStrategy } from "./IndexYieldVault.t.sol";
import { MockERC20 } from "./mocks/MockERC20.sol";
import {
    BlockableToken,
    PoolsToken,
    PoolsWorld,
    PoolsWrappedNative
} from "./utils/PoolsWorld.sol";

/// @notice `IndexPoolZap` on the real singleton: a USDC (6) / WHYPE (18) / UBTC (8) pool at
/// $1 / $50 / $100k, weights 40/40/20, $10M deep, 1M shares.
contract IndexPoolZapTest is PoolsWorld {
    MockERC20 internal usdc;
    PoolsWrappedNative internal whype;
    MockERC20 internal ubtc;
    MockERC20 internal rewardTok;

    uint256 internal id;
    ERC20 internal pool;
    address[] internal list;
    IndexYieldVaultFactory internal vaultFactory;
    IndexYieldVault internal vault;
    IndexPoolZap internal zap;

    address internal curator = address(0xC0FFEE);
    address internal alice = address(0xA11CE);
    address internal bob = address(0xB0B);

    function setUp() public override {
        super.setUp();
        usdc = new MockERC20("USDC", "USDC", 6);
        whype = new PoolsWrappedNative();
        ubtc = new MockERC20("UBTC", "UBTC", 8);
        rewardTok = new MockERC20("RWD", "RWD", 18);

        address[] memory toks = new address[](3);
        toks[0] = address(usdc);
        toks[1] = address(whype);
        toks[2] = address(ubtc);
        uint256[] memory wts = new uint256[](3);
        wts[0] = 0.4e18;
        wts[1] = 0.4e18;
        wts[2] = 0.2e18;
        uint256[] memory bals = new uint256[](3);
        bals[0] = 4_000_000e6; // $4M
        bals[1] = 80_000e18; // $4M at $50
        bals[2] = 20e8; // $2M at $100k
        // This contract trades with the rest, to accrue fees.
        usdc.mint(address(this), 1e30);
        whype.mint(address(this), 1e40);
        ubtc.mint(address(this), 1e30);
        id = _startPoolOn(pools, toks, wts, bals, 1_000_000e18);
        pool = _share(id);
        list = pools.tokens(id);

        vaultFactory = new IndexYieldVaultFactory(pools);
        StubYieldStrategy strat = new StubYieldStrategy(address(pool), address(rewardTok));
        IndexYieldVault.Config memory cfg = IndexYieldVault.Config({
            name: "Zapped Vault",
            symbol: "zIDX",
            indexPool: address(pool),
            strategy: address(strat),
            curator: curator,
            rewardPeriod: 1 days,
            feeBps: 0,
            keeperBountyBps: 0,
            minHarvestShares: 1e14
        });
        vault = IndexYieldVault(vaultFactory.createVault(cfg));
        strat.bindVault(address(vault));

        pool.transfer(curator, 10_000e18);
        vm.startPrank(curator);
        pool.approve(address(vault), 1_000e18);
        vault.seed(1_000e18, curator);
        vm.stopPrank();

        zap = new IndexPoolZap(pools, IZapVaultFactory(address(vaultFactory)), address(whype));
    }

    function test_zapJoinAndExitDirectIndexPoolWithErc20() public {
        usdc.mint(alice, 10_000e6);
        uint256[] memory autoSplit = new uint256[](0);

        vm.startPrank(alice);
        usdc.approve(address(zap), 10_000e6);
        uint256 shares = zap.zapJoin(
            address(pool), address(usdc), 10_000e6, autoSplit, 990e18, alice, block.timestamp
        );
        vm.stopPrank();

        // $10k into $10M / 1M shares pool ~= 1,000 shares minus 0.3% fee on 60% swapped
        assertGt(shares, 995e18);
        assertEq(pool.balanceOf(alice), shares);
        _assertZero(pools.earned(id, alice), "fresh shares carry no fees");
        _assertZapClean();

        // `quoteZapExit` is an upper estimate: it prices every swap leg at the pre-exit
        // balances. Measured here: quote 9,956.542921, actual 9,954.563860 USDC, a 1.99 bps gap.
        // Callers apply their own tolerance; 3 bps covers the gap with 1.5x headroom.
        uint256 quoted = zap.quoteZapExit(address(pool), shares, address(usdc));
        uint256 floor = quoted - quoted * 3 / 10_000;
        vm.startPrank(alice);
        pool.approve(address(zap), shares);
        // The raw quote as the minimum overshoots on this multi-token pool.
        vm.expectRevert(IndexPoolZap.Slippage.selector);
        zap.zapExit(address(pool), shares, address(usdc), quoted, alice, block.timestamp);
        uint256 usdcOut =
            zap.zapExit(address(pool), shares, address(usdc), floor, alice, block.timestamp);
        vm.stopPrank();

        assertLe(usdcOut, quoted, "quote is an upper estimate");
        assertGe(usdcOut, floor, "within 3 bps of the quote");
        assertGt(usdcOut, 9_900e6);
        assertEq(pool.balanceOf(alice), 0);
        _assertZapClean();
    }

    function test_zapJoinAndExitWithNativeGasAndDustRefund() public {
        vm.deal(alice, 200e18); // $10,000 at $50/HYPE
        uint256[] memory autoSplit = new uint256[](0);

        vm.prank(alice);
        uint256 shares = zap.zapJoin{ value: 200e18 }(
            address(pool), address(0), 200e18, autoSplit, 990e18, alice, block.timestamp
        );

        assertGt(shares, 995e18);
        assertEq(pool.balanceOf(alice), shares);
        _assertZapClean();

        // Exit all shares back to native gas (HYPE)
        uint256 ethBefore = alice.balance;
        vm.startPrank(alice);
        pool.approve(address(zap), shares);
        uint256 nativeOut =
            zap.zapExit(address(pool), shares, address(0), 198e18, alice, block.timestamp);
        vm.stopPrank();

        assertGt(nativeOut, 198e18);
        assertEq(alice.balance, ethBefore + nativeOut);
        _assertZapClean();
    }

    function test_zapJoinWithCustomSwapAmounts() public {
        usdc.mint(alice, 10_000e6);
        // Indexed by the pool's token order, which is by address.
        uint256[] memory custom = new uint256[](3);
        custom[_indexOf(address(whype))] = 4_005e6; // swap to WHYPE
        custom[_indexOf(address(ubtc))] = 2_002e6; // swap to UBTC

        vm.startPrank(alice);
        usdc.approve(address(zap), 10_000e6);
        uint256 shares = zap.zapJoin(
            address(pool), address(usdc), 10_000e6, custom, 995e18, alice, block.timestamp
        );
        vm.stopPrank();

        assertGt(shares, 995e18);
        _assertZapClean();
    }

    function test_zapDepositAndRedeemVaultPreservesAccruedRewards() public {
        vm.deal(alice, 200e18);
        uint256[] memory autoSplit = new uint256[](0);

        vm.prank(alice);
        (uint256 idxShares, uint256 vShares) = zap.zapDepositVault{ value: 200e18 }(
            address(vault), address(0), 200e18, autoSplit, 990e18, alice, block.timestamp
        );
        assertGt(idxShares, 995e18);
        assertEq(vault.balanceOf(alice), vShares);
        _assertZapClean();

        // Fees accrue, harvest runs, rewards stream for 1 day
        _accrueFees(id);
        vault.harvest("");
        vm.warp(block.timestamp + 1 days);

        uint256 earnedBefore = vault.earned(alice);
        assertGt(earnedBefore, 0);

        // Alice zaps out of the vault into USDC; her vault rewards stay 100% claimable by Alice!
        vm.startPrank(alice);
        vault.approve(address(zap), vShares);
        (uint256 redeemedIdx, uint256 usdcOut) = zap.zapRedeemVault(
            address(vault), vShares, address(usdc), 8_500e6, bob, block.timestamp
        );
        uint256 claimedRewards = vault.claim();
        vm.stopPrank();

        assertGt(redeemedIdx, 0);
        assertGt(usdcOut, 8_500e6);
        assertEq(usdc.balanceOf(bob), usdcOut);
        assertEq(claimedRewards, earnedBefore);
        assertEq(rewardTok.balanceOf(alice), earnedBefore);
        assertEq(vault.earned(address(zap)), 0);
        _assertZapClean();
    }

    function test_rejectsInvalidPoolsTokensAndDirectEther() public {
        uint256[] memory empty = new uint256[](0);

        vm.expectRevert(IndexPoolZap.UnknownPool.selector);
        zap.zapJoin(address(0xDEAD), address(usdc), 100e6, empty, 0, alice, block.timestamp);

        vm.expectRevert(IndexPoolZap.UnknownVault.selector);
        zap.zapDepositVault(
            address(0xDEAD), address(usdc), 100e6, empty, 0, alice, block.timestamp
        );

        vm.expectRevert(IndexPoolZap.TokenNotInPool.selector);
        zap.zapJoin(address(pool), address(rewardTok), 100e18, empty, 0, alice, block.timestamp);

        // A real share of another singleton is unknown to this zap (S14).
        IIndexPools other = _deploySingleton();
        uint256[] memory amounts = new uint256[](3);
        amounts[0] = 1e12;
        amounts[1] = 1e24;
        amounts[2] = 1e12;
        uint256 foreignId = _startPoolOn(other, list, pools.weights(id), amounts, 1e24);
        address foreign = IndexPoolsAux(address(other)).pool(foreignId).share;
        vm.expectRevert(IndexPoolZap.UnknownPool.selector);
        zap.zapJoin(foreign, address(usdc), 100e6, empty, 0, alice, block.timestamp);

        vm.deal(alice, 1e18);
        vm.prank(alice);
        (bool ok,) = address(zap).call{ value: 1e18 }("");
        assertFalse(ok);
    }

    /// A small exit from a pool whose second token is worth almost nothing per wei: the
    /// 1e5 wei of it that exits is below the singleton's `MIN_TRADE` (1e6), so the pool cannot
    /// swap it. It is forwarded raw instead of reverting.
    function test_zapExitForwardsDustBelowMinTradeInsteadOfReverting() public {
        PoolsToken dust = new PoolsToken();
        dust.mint(address(this), 1e11);
        address[] memory toks = new address[](2);
        toks[0] = address(usdc);
        toks[1] = address(dust);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 1_000_000e6;
        amounts[1] = 1e11;
        uint256 pid = _startPoolOn(pools, toks, _equalWeights(2), amounts, 1e22);
        ERC20 share = _share(pid);
        uint256 shares = 1e16;
        uint256[] memory exited = pools.previewExit(pid, shares);
        uint256 dustIdx = pools.tokens(pid)[0] == address(dust) ? 0 : 1;
        assertGt(exited[dustIdx], 0, "some dust exits");
        assertLt(exited[dustIdx], 1e6, "below MIN_TRADE");

        share.transfer(alice, shares);
        vm.startPrank(alice);
        share.approve(address(zap), shares);
        uint256 out =
            zap.zapExit(address(share), shares, address(usdc), 0, alice, block.timestamp);
        vm.stopPrank();

        assertEq(out, exited[1 - dustIdx]);
        assertEq(usdc.balanceOf(alice), out);
        assertEq(dust.balanceOf(alice), exited[dustIdx], "dust forwarded raw");
        assertEq(dust.balanceOf(address(zap)), 0);
        assertEq(share.balanceOf(address(zap)), 0);
        _assertZero(pools.earned(pid, address(zap)), "Z1");
        _assertZapClean();
    }

    function testFuzz_zapJoinAndExitLeavesZeroBalanceAndApprovals(uint96 rawUsdc) public {
        uint256 amountIn = bound(uint256(rawUsdc), 100e6, 200_000e6);
        usdc.mint(alice, amountIn);
        uint256[] memory empty = new uint256[](0);

        vm.startPrank(alice);
        usdc.approve(address(zap), amountIn);
        uint256 shares = zap.zapJoin(
            address(pool), address(usdc), amountIn, empty, 1, alice, block.timestamp
        );
        pool.approve(address(zap), shares);
        uint256 out =
            zap.zapExit(address(pool), shares, address(usdc), 1, alice, block.timestamp);
        vm.stopPrank();

        assertGt(shares, 0);
        assertGt(out, 0);
        assertLe(out, amountIn);
        _assertZapClean();
    }

    // ---------------------------------------------------------------- fees and the zap (S8)

    /// Shares that carry fees: the exit pays them to the receiver (compared with the same exit
    /// after Alice collected them herself), and the next user's zap-in gets none of them.
    function test_zapExitPaysCarriedFeesAndNextJoinGetsNoWindfall() public {
        pool.transfer(alice, 10_000e18);
        _accrueFees(id);
        uint256[] memory owed = pools.earned(id, alice);
        uint256 usdcIdx = _indexOf(address(usdc));
        for (uint256 i; i < owed.length; i++) {
            assertGt(owed[i], 0, "Alice's shares carry fees");
        }

        uint256 snapshot = vm.snapshotState();
        vm.prank(alice);
        pools.collect(id, list);
        uint256 withoutFees = _zapExitAll(alice);
        vm.revertToState(snapshot);

        uint256 usdcOut = _zapExitAll(alice);
        assertGe(usdcOut, withoutFees + owed[usdcIdx], "the fees are paid with the exit");
        assertEq(usdc.balanceOf(bob), usdcOut);
        _assertZero(pools.earned(id, alice), "Alice's fees left with her shares");
        _assertZapClean();

        address carol = address(0xCA201);
        usdc.mint(carol, 10_000e6);
        vm.startPrank(carol);
        usdc.approve(address(zap), 10_000e6);
        zap.zapJoin(
            address(pool), address(usdc), 10_000e6, new uint256[](0), 1, carol, block.timestamp
        );
        vm.stopPrank();
        _assertZero(pools.earned(id, carol), "no windfall");
        _assertZapClean();
    }

    function _zapExitAll(address who) internal returns (uint256 usdcOut) {
        uint256 shares = pool.balanceOf(who);
        vm.startPrank(who);
        pool.approve(address(zap), shares);
        usdcOut = zap.zapExit(address(pool), shares, address(usdc), 0, bob, block.timestamp);
        vm.stopPrank();
    }

    /// The vault's collect failed for a token that blocks the vault (not the zap): the fees of
    /// that token travel with the redeemed shares to the zap, which collects them and pays them
    /// to the receiver. The vault keeps the rest of what it is owed.
    function test_zapRedeemFromVaultWhoseCollectFailed() public {
        (uint256 pid, address[] memory toks, IndexYieldVault v) = _vaultOnBlockablePool();
        ERC20 share = _share(pid);

        _fund(alice, toks, 1e30);
        vm.startPrank(alice);
        ERC20(toks[0]).approve(address(zap), 2_000e18);
        (uint256 idxShares, uint256 vShares) = zap.zapDepositVault(
            address(v), toks[0], 2_000e18, new uint256[](0), 1, alice, block.timestamp
        );
        vm.stopPrank();

        _accrueFees(pid);
        uint256[] memory owed = pools.earned(pid, address(v));
        uint256 moved = owed[0] * idxShares / v.principalShares();
        vm.prank(alice);
        v.approve(address(zap), vShares);

        // The same redeem while the vault can collect: nothing travels.
        uint256 snapshot = vm.snapshotState();
        vm.prank(alice);
        (, uint256 honest) =
            zap.zapRedeemVault(address(v), vShares, toks[0], 0, bob, block.timestamp);
        vm.revertToState(snapshot);

        BlockableToken(toks[0]).setBlocked(address(v), true);
        vm.prank(alice);
        (, uint256 out) =
            zap.zapRedeemVault(address(v), vShares, toks[0], 0, bob, block.timestamp);

        assertGt(moved, 0);
        assertEq(out, honest + moved, "the stuck fees reached the receiver");
        assertEq(ERC20(toks[0]).balanceOf(bob), out);
        assertEq(pools.earned(pid, address(v))[0], owed[0] - moved, "the vault keeps the rest");
        assertEq(ERC20(toks[1]).balanceOf(address(v)), owed[1], "the retry collected token 1");
        _assertZero(pools.earned(pid, address(zap)), "Z1");
        _assertZero(_balancesOf(toks, address(zap)), "Z1");
        assertEq(share.balanceOf(address(zap)), 0, "Z1");
    }

    /// A vault over a pool of two `BlockableToken`s, seeded with 1,000 shares.
    function _vaultOnBlockablePool()
        internal
        returns (uint256 pid, address[] memory toks, IndexYieldVault v)
    {
        toks = new address[](2);
        toks[0] = address(new BlockableToken());
        toks[1] = address(new BlockableToken());
        if (toks[1] < toks[0]) (toks[0], toks[1]) = (toks[1], toks[0]);
        pid = _createPool(toks, _equalWeights(2), FEE);
        ERC20 share = _share(pid);
        StubYieldStrategy strat = new StubYieldStrategy(address(share), address(rewardTok));
        IndexYieldVault.Config memory cfg = IndexYieldVault.Config({
            name: "Blocked",
            symbol: "BLK",
            indexPool: address(share),
            strategy: address(strat),
            curator: curator,
            rewardPeriod: 1 days,
            feeBps: 0,
            keeperBountyBps: 0,
            minHarvestShares: 0
        });
        v = IndexYieldVault(vaultFactory.createVault(cfg));
        strat.bindVault(address(v));
        share.transfer(curator, 1_000e18);
        vm.startPrank(curator);
        share.approve(address(v), 1_000e18);
        v.seed(1_000e18, curator);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- helpers

    function _indexOf(address token) internal view returns (uint256) {
        for (uint256 i; i < list.length; i++) {
            if (list[i] == token) return i;
        }
        revert("not in pool");
    }

    function _balancesOf(address[] memory toks, address who)
        internal
        view
        returns (uint256[] memory amounts)
    {
        amounts = new uint256[](toks.length);
        for (uint256 i; i < toks.length; i++) {
            amounts[i] = ERC20(toks[i]).balanceOf(who);
        }
    }

    function _assertZero(uint256[] memory amounts, string memory what) internal pure {
        for (uint256 i; i < amounts.length; i++) {
            assertEq(amounts[i], 0, what);
        }
    }

    /// Z1: no token, share or native gas, no allowance, and no uncollected fee on the zap.
    function _assertZapClean() internal view {
        assertEq(address(zap).balance, 0);
        assertEq(usdc.balanceOf(address(zap)), 0);
        assertEq(whype.balanceOf(address(zap)), 0);
        assertEq(ubtc.balanceOf(address(zap)), 0);
        assertEq(pool.balanceOf(address(zap)), 0);
        assertEq(vault.balanceOf(address(zap)), 0);
        assertEq(usdc.allowance(address(zap), address(pools)), 0);
        assertEq(whype.allowance(address(zap), address(pools)), 0);
        assertEq(ubtc.allowance(address(zap), address(pools)), 0);
        assertEq(pool.allowance(address(zap), address(vault)), 0);
        _assertZero(pools.earned(id, address(zap)), "zap earned is zero");
    }
}
