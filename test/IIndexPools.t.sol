// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { console2 } from "forge-std/console2.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IndexPools } from "szr/index/pools/IndexPools.sol";
import { IIndexPools, IIndexShare } from "../src/interfaces/IIndexPools.sol";
import { PoolsToken, PoolsWorld } from "./utils/PoolsWorld.sol";

/// @notice A contract fee holder, like the vault, that measures its own `collect` call.
contract CollectProbe {
    IIndexPools internal immutable pools;

    constructor(IIndexPools pools_) {
        pools = pools_;
    }

    /// Gas from just before the call to just after, so it includes the CALL itself.
    function collect(uint256 id, address[] calldata tokens) external returns (uint256 used) {
        uint256 start = gasleft();
        pools.collect(id, tokens);
        used = start - gasleft();
    }

    function sweep(address[] calldata tokens) external {
        for (uint256 i; i < tokens.length; i++) {
            ERC20 token = ERC20(tokens[i]);
            token.transfer(msg.sender, token.balanceOf(address(this)));
        }
    }
}

/// @notice Writes `n` new storage slots, then calls a token that burns all its gas and reverts.
contract SlotProbe {
    mapping(uint256 slot => uint256) internal slots;

    function write(uint256 n, address burner) external {
        for (uint256 i; i < n; i++) {
            slots[i] = 1;
        }
        (bool ok,) = burner.call(abi.encodeCall(ERC20.transfer, (address(this), 0)));
        require(ok, "burned");
    }
}

/// @notice Calls every function of `IIndexPools` on the real singleton and pins, to the unit,
/// the fee-travel behaviours the vault, strategies and zap port relies on.
contract IIndexPoolsTest is PoolsWorld {
    uint256 internal id;
    address[] internal list;
    ERC20 internal share;
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");

    function setUp() public override {
        super.setUp();
        id = _pool(2);
        list = pools.tokens(id);
        share = _share(id);
        _fund(alice, list, 1e30);
        _fund(bob, list, 1e30);
        // Alice and Bob hold shares from before any fee, so all they earn comes after.
        share.transfer(alice, 100_000e18 + 7);
        share.transfer(bob, 50_000e18 + 3);
    }

    // ---------------------------------------------------------------- every function

    function test_views() public view {
        address[] memory fee = pools.feeTokens(id);
        assertEq(fee.length, 2);
        assertEq(fee[0], list[0]);
        assertEq(fee[1], list[1]);
        assertLt(uint160(list[0]), uint160(list[1]));
        assertEq(pools.weights(id)[0], 5e17);
        assertEq(pools.weights(id)[1], 5e17);
        assertEq(pools.balances(id)[0], START_UNITS);
        assertEq(pools.balances(id)[1], START_UNITS);
        assertEq(pools.totalSupply(id), START_SHARES);
        assertEq(share.totalSupply(), START_SHARES);
        assertEq(pools.idOf(address(share)), id);
        assertEq(IIndexShare(address(share)).pools(), address(pools));
        uint256[] memory joinIn = pools.previewJoin(id, 3e18);
        assertEq(joinIn[0], 3e18);
        uint256[] memory exitOut = pools.previewExit(id, 3e18);
        assertEq(exitOut[1], 3e18);
        assertEq(pools.earned(id, alice).length, 2);
    }

    function test_joinAndExitMatchPreview() public {
        uint256 shares = 12_345e18 + 11;
        uint256[] memory expected = pools.previewJoin(id, shares);
        uint256[] memory before = _balances(alice);
        vm.prank(alice);
        pools.join(id, shares, expected, FAR);
        assertEq(before[0] - _balanceOf(list[0], alice), expected[0]);
        assertEq(before[1] - _balanceOf(list[1], alice), expected[1]);
        assertEq(pools.totalSupply(id), START_SHARES + shares);

        expected = pools.previewExit(id, shares);
        before = _balances(alice);
        vm.prank(alice);
        pools.exit(id, shares, expected, new address[](0), FAR);
        assertEq(_balanceOf(list[0], alice) - before[0], expected[0]);
        assertEq(_balanceOf(list[1], alice) - before[1], expected[1]);
        assertEq(pools.totalSupply(id), START_SHARES);
    }

    function test_swapMatchesQuoteBothKinds() public {
        (uint256 quotedIn, uint256 quotedOut) =
            pools.quoteSwap(id, list[0], list[1], 5e18, true);
        assertEq(quotedIn, 5e18);
        IIndexPools.Step[] memory steps = new IIndexPools.Step[](1);
        steps[0] = IIndexPools.Step({
            id: id,
            tokenIn: list[0],
            tokenOut: list[1],
            amount: 5e18,
            exactIn: true,
            limit: quotedOut
        });
        (uint256[] memory ins, uint256[] memory outs) = pools.swap(steps, alice, FAR);
        assertEq(ins[0], quotedIn);
        assertEq(outs[0], quotedOut);
        assertEq(_balanceOf(list[1], alice), 1e30 + quotedOut);

        // Exact out with `limit != amount`: a swapped field order would revert or misprice.
        (quotedIn, quotedOut) = pools.quoteSwap(id, list[1], list[0], 2e18, false);
        assertEq(quotedOut, 2e18);
        steps[0] = IIndexPools.Step({
            id: id,
            tokenIn: list[1],
            tokenOut: list[0],
            amount: 2e18,
            exactIn: false,
            limit: quotedIn
        });
        (ins, outs) = pools.swap(steps, bob, FAR);
        assertEq(ins[0], quotedIn);
        assertEq(outs[0], 2e18);
    }

    /// The interface's `Step` encodes field for field like the singleton's own.
    function test_stepLayoutMatchesSingleton() public pure {
        IIndexPools.Step memory ours = IIndexPools.Step({
            id: 1, tokenIn: address(2), tokenOut: address(3), amount: 4, exactIn: true, limit: 6
        });
        IndexPools.Step memory theirs = IndexPools.Step({
            id: 1, tokenIn: address(2), tokenOut: address(3), amount: 4, exactIn: true, limit: 6
        });
        assertEq(abi.encode(ours), abi.encode(theirs));
    }

    function test_skewMovesThePoolByTwentyPercent() public {
        uint256 out = _skew(id, 0, 1, 2_000);
        assertEq(pools.balances(id)[0], START_UNITS + 200_000e18 - 200_000e18 * FEE / 1e18);
        assertEq(pools.balances(id)[1], START_UNITS - out);
        assertGt(out, 150_000e18);
    }

    function test_feeTokensEqualTokensForPlainPools() public {
        uint256 big = _pool(8);
        address[] memory tokens = pools.tokens(big);
        address[] memory fee = pools.feeTokens(big);
        assertEq(fee.length, 8);
        for (uint256 i; i < 8; i++) {
            assertEq(fee[i], tokens[i]);
        }
        assertEq(pools.earned(big, address(this)).length, 8);
    }

    function test_idOf() public {
        assertEq(id, 1);
        assertEq(pools.idOf(address(share)), 1);
        assertEq(pools.idOf(makeAddr("random")), 0);
        assertEq(pools.idOf(list[0]), 0);
        assertEq(pools.idOf(address(pools)), 0);
        uint256 second = _pool(2);
        assertEq(pools.idOf(address(_share(second))), second);
        assertEq(IIndexShare(address(_share(second))).pools(), address(pools));
    }

    // ---------------------------------------------------------------- fee travel

    function test_accrueFeesCreditsEveryToken() public {
        _accrueFees(id);
        uint256[] memory owed = pools.earned(id, alice);
        assertGt(owed[0], 0);
        assertGt(owed[1], 0);
    }

    function test_shareTransferMovesProRataEarned() public {
        _accrueFees(id);
        uint256[] memory aliceBefore = pools.earned(id, alice);
        uint256 balance = share.balanceOf(alice);
        uint256 amount = balance / 3 + 5;
        // Bob already holds shares and earned, as the vault does.
        uint256[] memory bobBefore = pools.earned(id, bob);
        assertGt(bobBefore[0], 0);
        vm.prank(alice);
        share.transfer(bob, amount);
        uint256[] memory aliceAfter = pools.earned(id, alice);
        uint256[] memory bobAfter = pools.earned(id, bob);
        for (uint256 i; i < 2; i++) {
            uint256 moved = aliceBefore[i] * amount / balance;
            assertGt(moved, 0);
            assertEq(bobAfter[i], bobBefore[i] + moved);
            assertEq(aliceAfter[i], aliceBefore[i] - moved);
        }
    }

    function test_exitMovesNoEarnedAndExiterCanCollect() public {
        _accrueFees(id);
        uint256[] memory owed = pools.earned(id, alice);
        uint256[] memory bobOwed = pools.earned(id, bob);
        uint256 shares = share.balanceOf(alice);
        vm.prank(alice);
        pools.exit(id, shares, new uint256[](2), new address[](0), FAR);
        assertEq(share.balanceOf(alice), 0);
        _assertEarned(alice, owed);
        _assertEarned(bob, bobOwed);
        uint256[] memory before = _balances(alice);
        vm.prank(alice);
        uint256[] memory paid = pools.collect(id, list);
        assertEq(paid[0], owed[0]);
        assertEq(paid[1], owed[1]);
        assertEq(_balanceOf(list[0], alice) - before[0], owed[0]);
        assertEq(_balanceOf(list[1], alice) - before[1], owed[1]);
        _assertEarned(alice, new uint256[](2));
    }

    function test_joinMovesNoEarned() public {
        _accrueFees(id);
        uint256[] memory owed = pools.earned(id, alice);
        vm.prank(alice);
        pools.join(id, 7_777e18 + 1, _maxes(), FAR);
        _assertEarned(alice, owed);

        // Freshly joined shares carry nothing, and a transfer of them moves nothing.
        _fund(carol, list, 1e30);
        vm.prank(carol);
        pools.join(id, 9_999e18, _maxes(), FAR);
        _assertEarned(carol, new uint256[](2));
        address dave = makeAddr("dave");
        vm.prank(carol);
        share.transfer(dave, 9_999e18);
        _assertEarned(carol, new uint256[](2));
        _assertEarned(dave, new uint256[](2));
    }

    function test_collectPaysCallerOnly() public {
        _accrueFees(id);
        uint256[] memory aliceOwed = pools.earned(id, alice);
        uint256[] memory bobOwed = pools.earned(id, bob);
        uint256[] memory bobBefore = _balances(bob);
        uint256[] memory poolsBefore = _balances(address(pools));
        uint256[] memory aliceBefore = _balances(alice);
        vm.prank(alice);
        pools.collect(id, list);
        for (uint256 i; i < 2; i++) {
            assertEq(_balanceOf(list[i], alice) - aliceBefore[i], aliceOwed[i]);
            assertEq(poolsBefore[i] - _balanceOf(list[i], address(pools)), aliceOwed[i]);
            assertEq(_balanceOf(list[i], bob), bobBefore[i]);
        }
        _assertEarned(alice, new uint256[](2));
        _assertEarned(bob, bobOwed);
    }

    function test_collectRevertsWholeOnPausedTokenAndSucceedsPerToken() public {
        _accrueFees(id);
        uint256[] memory owed = pools.earned(id, alice);
        assertGt(owed[0], 0);
        PoolsToken(list[0]).setMode(PoolsToken.Mode.Paused);
        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        vm.prank(alice);
        pools.collect(id, list);
        _assertEarned(alice, owed);

        address[] memory one = new address[](1);
        one[0] = list[1];
        uint256 before = _balanceOf(list[1], alice);
        vm.prank(alice);
        pools.collect(id, one);
        assertEq(_balanceOf(list[1], alice) - before, owed[1]);
        assertEq(pools.earned(id, alice)[0], owed[0]);
        assertEq(pools.earned(id, alice)[1], 0);

        PoolsToken(list[0]).setMode(PoolsToken.Mode.Normal);
        one[0] = list[0];
        vm.prank(alice);
        pools.collect(id, one);
        assertEq(_balanceOf(list[0], alice), 1e30 + owed[0]);
        _assertEarned(alice, new uint256[](2));
    }

    function test_collectWithGasBurningTokenUsesOnlyItsCap() public {
        _accrueFees(id);
        uint256[] memory owed = pools.earned(id, alice);
        PoolsToken(list[1]).setMode(PoolsToken.Mode.Burn);
        uint256 cap = 1_000_000;
        uint256 perSlot = _stateGasReturnedPerSlot(cap);
        vm.startStateDiffRecording();
        uint256 start = gasleft();
        vm.prank(alice);
        (bool ok,) = address(pools).call{ gas: cap }(abi.encodeCall(pools.collect, (id, list)));
        uint256 used = start - gasleft();
        uint256 created = _slotsCreated(vm.stopAndReturnStateDiff());
        assertFalse(ok);
        // The token burns 63/64 of what the singleton forwards; the rest pays for the revert.
        // Under Amsterdam (EIP-8037) a new storage slot is also charged state gas, and a frame
        // that reverts is handed that state gas back, as no slot was created after all. So the
        // caller gets back `perSlot` for each slot `collect` created before the burning
        // transfer (two holder checkpoints here, about 96k each); before Amsterdam `perSlot`
        // is 0 and the bound is the old one.
        console2.log("used", used, "slots created", created);
        console2.log("state gas handed back per slot", perSlot);
        assertGt(used + created * perSlot, cap * 9 / 10);
        assertLt(used, cap + 50_000);
        _assertEarned(alice, owed);

        address[] memory one = new address[](1);
        one[0] = list[0];
        vm.prank(alice);
        pools.collect(id, one);
        assertEq(pools.earned(id, alice)[0], 0);
        assertEq(pools.earned(id, alice)[1], owed[1]);
    }

    /// Gas a capped, reverting call hands back for each slot it created: the call that wrote
    /// one slot less the call that wrote none. Zero before Amsterdam.
    function _stateGasReturnedPerSlot(uint256 cap) internal returns (uint256) {
        SlotProbe probe = new SlotProbe();
        _probeGas(probe, 1, cap); // warms the probe and the token
        uint256 none = _probeGas(probe, 0, cap);
        uint256 one = _probeGas(probe, 1, cap);
        return none > one ? none - one : 0;
    }

    function _probeGas(SlotProbe probe, uint256 n, uint256 cap)
        internal
        returns (uint256 used)
    {
        uint256 start = gasleft();
        (bool ok,) =
            address(probe).call{ gas: cap }(abi.encodeCall(SlotProbe.write, (n, list[1])));
        used = start - gasleft();
        assertFalse(ok, "the token burned the probe's gas");
    }

    /// Storage slots zero before the call and non-zero at its end (a slot set and cleared
    /// again inside the call, like `collect`'s `earned`, creates nothing), reverted or not.
    function _slotsCreated(Vm.AccountAccess[] memory accesses)
        internal
        pure
        returns (uint256 created)
    {
        uint256 total;
        for (uint256 i; i < accesses.length; i++) {
            total += accesses[i].storageAccesses.length;
        }
        bytes32[] memory keys = new bytes32[](total);
        bool[] memory wasZero = new bool[](total);
        bool[] memory isZero = new bool[](total);
        uint256 seen;
        for (uint256 i; i < accesses.length; i++) {
            Vm.StorageAccess[] memory slots = accesses[i].storageAccesses;
            for (uint256 j; j < slots.length; j++) {
                if (!slots[j].isWrite) continue;
                bytes32 key = keccak256(abi.encode(slots[j].account, slots[j].slot));
                uint256 at = _find(keys, seen, key);
                if (at == seen) {
                    keys[seen] = key;
                    wasZero[seen] = slots[j].previousValue == 0;
                    seen++;
                }
                isZero[at] = slots[j].newValue == 0;
            }
        }
        for (uint256 k; k < seen; k++) {
            if (!wasZero[k]) continue;
            if (!isZero[k]) created++;
        }
    }

    function _find(bytes32[] memory keys, uint256 count, bytes32 key)
        internal
        pure
        returns (uint256 at)
    {
        for (at = 0; at < count; at++) {
            if (keys[at] == key) return at;
        }
    }

    // ---------------------------------------------------------------- gas for the vault's caps

    /// Logs the gas a contract holder spends on `collect` (what a `{gas: cap}` call must
    /// cover; refunds come later) on plain 2- and 8-token pools. Forge starts every top-level
    /// call from the test with cold storage, so each figure is a cold one.
    function test_gasCollect() public {
        for (uint256 n = 2; n <= 8; n += 6) {
            for (uint256 kind; kind < 3; kind++) {
                uint256 all = _measureCollect(n, true, kind, false);
                uint256 one = _measureCollect(n, false, kind, false);
                console2.log("tokens", n, "kind", kind);
                console2.log("  all", all, "single", one);
            }
        }
        console2.log("donations releasing, first-ever: 2 all, 2 single, 8 all, 8 single");
        console2.log(_measureCollect(2, true, 0, true), _measureCollect(2, false, 0, true));
        console2.log(_measureCollect(8, true, 0, true), _measureCollect(8, false, 0, true));
    }

    /// `kind` 0: first-ever collect, holder holds none of any token. 1: repeat, holder kept
    /// the tokens of its first collect. 2: repeat, holder emptied its balances (a vault after
    /// a harvest). Each measurement runs on fresh state.
    function _measureCollect(uint256 n, bool all, uint256 kind, bool donated)
        internal
        returns (uint256 gasUsed)
    {
        uint256 snapshot = vm.snapshotState();
        uint256 pool = _pool(n);
        address[] memory tokens = pools.tokens(pool);
        CollectProbe holder = new CollectProbe(pools);
        _share(pool).transfer(address(holder), 100_000e18);
        _accrueFees(pool);
        if (kind != 0) {
            holder.collect(pool, tokens);
            _accrueFees(pool);
        }
        if (kind == 2) holder.sweep(tokens);
        if (donated) _donateAll(pool, tokens);
        address[] memory asked = tokens;
        if (!all) {
            asked = new address[](1);
            asked[0] = tokens[0];
        }
        gasUsed = holder.collect(pool, asked);
        vm.revertToState(snapshot);
    }

    function _donateAll(uint256 pool, address[] memory tokens) internal {
        for (uint256 i; i < tokens.length; i++) {
            admin.donate(pool, tokens[i], 1_000e18);
        }
        vm.warp(block.timestamp + 6 hours);
    }

    // ---------------------------------------------------------------- helpers

    function _assertEarned(address holder, uint256[] memory expected) internal view {
        uint256[] memory actual = pools.earned(id, holder);
        assertEq(actual.length, expected.length);
        for (uint256 i; i < actual.length; i++) {
            assertEq(actual[i], expected[i]);
        }
    }

    function _balances(address who) internal view returns (uint256[] memory result) {
        result = new uint256[](list.length);
        for (uint256 i; i < list.length; i++) {
            result[i] = _balanceOf(list[i], who);
        }
    }

    function _balanceOf(address token, address who) internal view returns (uint256) {
        return ERC20(token).balanceOf(who);
    }

    function _maxes() internal pure returns (uint256[] memory result) {
        result = new uint256[](2);
        result[0] = FAR;
        result[1] = FAR;
    }
}
