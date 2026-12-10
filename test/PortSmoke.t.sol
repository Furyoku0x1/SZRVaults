// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IIndexPools } from "../src/interfaces/IIndexPools.sol";
import { IPriceOracle } from "../src/interfaces/IPriceOracle.sol";
import { ISwapAdapter } from "../src/interfaces/ISwapAdapter.sol";
import { IYieldStrategy } from "../src/interfaces/IYieldStrategy.sol";
import { BaseAccumulationStrategy } from "../src/strategies/BaseAccumulationStrategy.sol";
import {
    IndexPoolAccumulationStrategy
} from "../src/strategies/IndexPoolAccumulationStrategy.sol";
import { IndexYieldVault } from "../src/vault/IndexYieldVault.sol";
import { IndexYieldVaultFactory } from "../src/vault/IndexYieldVaultFactory.sol";
import { IndexPoolZap, IZapVaultFactory } from "../src/zap/IndexPoolZap.sol";
import { PoolsToken, PoolsWorld, PoolsWrappedNative } from "./utils/PoolsWorld.sol";

/// @notice Pulls every approved fee token and pays the vault the same amount of
/// `outputToken`, which it mints.
contract SmokeStrategy is IYieldStrategy {
    address public immutable indexPool;
    address public immutable outputToken;
    address public vault;
    mapping(address token => uint256) public received;

    constructor(address indexPool_, address outputToken_) {
        indexPool = indexPool_;
        outputToken = outputToken_;
    }

    function bind(address vault_) external {
        vault = vault_;
    }

    function executeHarvest(
        address[] calldata tokens,
        uint256[] calldata amounts,
        bytes calldata
    ) external returns (uint256 out) {
        require(msg.sender == vault, "not vault");
        for (uint256 i; i < tokens.length; i++) {
            if (amounts[i] == 0) continue;
            SafeTransferLib.safeTransferFrom(tokens[i], vault, address(this), amounts[i]);
            received[tokens[i]] += amounts[i];
            out += amounts[i];
        }
        PoolsToken(outputToken).mint(vault, out);
    }
}

/// @notice Every 18-decimal token is worth $1.
contract FlatOracle is IPriceOracle {
    function priceUsd(address) external pure returns (uint256) {
        return 1e18;
    }

    function valueUsd(address, uint256 amount) external pure returns (uint256) {
        return amount;
    }

    function quoteOut(address, uint256 amountIn, address) external pure returns (uint256) {
        return amountIn;
    }
}

/// @notice A share that claims the real singleton but is not one of its shares.
contract FakeShare {
    address public pools;

    constructor(address pools_) {
        pools = pools_;
    }
}

/// @notice External swap venue for the swap-and-join zap entries: takes `tokenIn` and mints
/// the same amount of `tokenOut` (a `PoolsToken`) to `recipient`.
contract MintingAdapter is ISwapAdapter {
    function swap(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256,
        address recipient,
        bytes calldata
    ) external returns (uint256) {
        SafeTransferLib.safeTransferFrom(tokenIn, msg.sender, address(this), amountIn);
        PoolsToken(tokenOut).mint(recipient, amountIn);
        return amountIn;
    }

    function checkRoute(address, address, bytes calldata) external pure { }
}

/// @notice One hop in front of the vault, as a router or multisig would be.
contract Forwarder {
    function forward(address target, bytes calldata data) external returns (bool ok) {
        (ok,) = target.call(data);
    }
}

/// @notice A pool token whose `balanceOf` costs over 60,000 gas.
contract HeavyBalanceToken is PoolsToken {
    function balanceOf(address owner) public view override returns (uint256) {
        uint256 stop = gasleft() - 60_000;
        while (gasleft() > stop) { }
        return super.balanceOf(owner);
    }
}

/// @notice Shared setup: a vault over a pool whose shares are held 1,000e18 by the vault
/// (Bob 400e18 seeded, Alice 600e18 deposited, plus the dead shares).
contract PortWorld is PoolsWorld {
    uint256 internal constant TX_LIMIT = 16_777_216;
    uint256 internal constant BOB_SHARES = 400e18;
    uint256 internal constant ALICE_SHARES = 600e18;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal dave = makeAddr("dave");

    function _vault(uint256 id, address out) internal returns (IndexYieldVault v) {
        SmokeStrategy strat = new SmokeStrategy(address(_share(id)), out);
        v = new IndexYieldVault(_config(id, address(strat)));
        strat.bind(address(v));
    }

    function _config(uint256 id, address strat)
        internal
        view
        returns (IndexYieldVault.Config memory)
    {
        return IndexYieldVault.Config({
            name: "Vault",
            symbol: "V",
            indexPool: address(_share(id)),
            strategy: strat,
            curator: address(this),
            rewardPeriod: 1 days,
            feeBps: 0,
            keeperBountyBps: 0,
            minHarvestShares: 0
        });
    }

    /// Bob seeds 400e18, Alice deposits 600e18, both before any fee is earned.
    function _fill(uint256 id, IndexYieldVault v) internal {
        ERC20 share = _share(id);
        share.approve(address(v), type(uint256).max);
        v.seed(BOB_SHARES + v.DEAD_SHARES(), bob);
        share.transfer(alice, ALICE_SHARES);
        vm.startPrank(alice);
        share.approve(address(v), type(uint256).max);
        v.deposit(ALICE_SHARES, alice);
        vm.stopPrank();
    }

    function _balances(address[] memory list, address who)
        internal
        view
        returns (uint256[] memory amounts)
    {
        amounts = new uint256[](list.length);
        for (uint256 i; i < list.length; i++) {
            amounts[i] = ERC20(list[i]).balanceOf(who);
        }
    }

    function _assertZero(uint256[] memory amounts, string memory what) internal pure {
        for (uint256 i; i < amounts.length; i++) {
            assertEq(amounts[i], 0, what);
        }
    }
}

/// @notice Vault, factory and real-strategy smoke tests on the real singleton.
contract PortSmokeTest is PortWorld {
    uint256 internal id;
    address[] internal list;
    ERC20 internal share;
    PoolsToken internal out;
    IndexYieldVault internal vault;

    function setUp() public override {
        super.setUp();
        id = _pool(2);
        list = pools.tokens(id);
        share = _share(id);
        out = new PoolsToken();
        vault = _vault(id, address(out));
        _fill(id, vault);
    }

    // ---------------------------------------------------------------- worked example (2.3)

    /// Row 1, the leak the rule exists for: a plain holder's transfer moves
    /// `earned * amount / balance` to the receiver.
    function test_row1_transferMovesEarned() public {
        address holder = makeAddr("holder");
        share.transfer(holder, 1000e18);
        _accrueFees(id);
        uint256[] memory before = pools.earned(id, holder);
        vm.prank(holder);
        share.transfer(bob, 400e18);
        uint256[] memory moved = pools.earned(id, bob);
        for (uint256 i; i < 2; i++) {
            assertGt(before[i], 0, "earned");
            assertEq(moved[i], before[i] * 400e18 / 1000e18, "40% travels");
        }
    }

    /// Row 2: the vault collects first, so nothing travels with Bob's shares.
    function test_row2_redeemCollectsFirst() public {
        _accrueFees(id);
        uint256[] memory owed = pools.earned(id, address(vault));
        vm.prank(bob);
        vault.redeem(BOB_SHARES, bob, bob);
        assertEq(share.balanceOf(bob), BOB_SHARES);
        _assertZero(pools.earned(id, bob), "nothing traveled to Bob");
        _assertZero(pools.earned(id, address(vault)), "vault collected all");
        uint256[] memory held = _balances(list, address(vault));
        for (uint256 i; i < 2; i++) {
            assertGt(owed[i], 0, "earned");
            assertEq(held[i], owed[i], "collected to the unit");
        }
        assertEq(vault.principalShares(), vault.totalSupply(), "V1");
    }

    /// Rows 3 and 4: a depositor's own fees travel in (`earned * 250 / 500`), and a deposit
    /// then redeem in the same block gains nothing.
    function test_row3_row4_depositThenRedeem() public {
        share.transfer(carol, 500e18);
        _accrueFees(id);
        uint256[] memory carolOwed = pools.earned(id, carol);
        uint256[] memory vaultOwed = pools.earned(id, address(vault));
        vm.startPrank(carol);
        share.approve(address(vault), 250e18);
        uint256 got = vault.deposit(250e18, carol);
        uint256[] memory moved = pools.earned(id, address(vault));
        uint256[] memory held = _balances(list, address(vault));
        for (uint256 i; i < 2; i++) {
            assertEq(held[i], vaultOwed[i], "vault collected before the pull");
            assertEq(moved[i], carolOwed[i] * 250e18 / 500e18, "half of Carol's fees moved");
        }
        vault.redeem(got, carol, carol);
        vm.stopPrank();
        uint256[] memory after_ = pools.earned(id, carol);
        uint256[] memory carolHeld = _balances(list, carol);
        for (uint256 i; i < 2; i++) {
            assertEq(after_[i], carolOwed[i] - moved[i], "Carol takes nothing back");
            assertEq(carolHeld[i], 0, "and is paid nothing");
        }
        _assertZero(pools.earned(id, address(vault)), "V2");
    }

    /// Row 5: with a fee token that cannot be paid, deposits are off.
    function test_row5_strictDepositRevertsWhilePaused() public {
        _accrueFees(id);
        PoolsToken(list[0]).setMode(PoolsToken.Mode.Paused);
        share.transfer(dave, 9000e18);
        vm.startPrank(dave);
        share.approve(address(vault), type(uint256).max);
        vm.expectRevert(IndexYieldVault.CollectFailed.selector);
        vault.deposit(9000e18, dave);
        vm.expectRevert(IndexYieldVault.CollectFailed.selector);
        vault.mint(9000e18, dave);
        vm.stopPrank();
    }

    /// Row 6: redeem works with a paused token; the other token is collected by the retry;
    /// the leaver takes `earned * 400 / 1000` of the stuck token only.
    function test_row6_redeemWithPausedToken() public {
        _accrueFees(id);
        uint256[] memory owed = pools.earned(id, address(vault));
        uint256 held = vault.principalShares();
        PoolsToken(list[0]).setMode(PoolsToken.Mode.Paused);
        assertFalse(vault.collectFees(), "best effort reports the failure");
        vm.prank(bob);
        vault.redeem(BOB_SHARES, bob, bob);
        uint256[] memory bobOwed = pools.earned(id, bob);
        assertEq(bobOwed[0], owed[0] * BOB_SHARES / held, "stuck token travels pro rata");
        assertEq(bobOwed[1], 0, "collected token does not");
        assertEq(ERC20(list[1]).balanceOf(address(vault)), owed[1], "retry collected it");
    }

    function test_redeemWithGasBurningToken() public {
        _accrueFees(id);
        uint256[] memory owed = pools.earned(id, address(vault));
        PoolsToken(list[0]).setMode(PoolsToken.Mode.Burn);
        vm.prank(bob);
        vault.redeem{ gas: TX_LIMIT }(BOB_SHARES, bob, bob);
        assertEq(share.balanceOf(bob), BOB_SHARES);
        assertEq(pools.earned(id, address(vault))[1], 0, "retry collected the other token");
        assertEq(ERC20(list[1]).balanceOf(address(vault)), owed[1], "to the unit");
    }

    function test_starvedCollectReverts() public {
        _accrueFees(id);
        uint256 cap = vault.collectGasAll();
        vm.prank(bob);
        vm.expectRevert(IndexYieldVault.InsufficientGas.selector);
        vault.redeem{ gas: cap }(BOB_SHARES, bob, bob);
    }

    // ---------------------------------------------------------------- collect and harvest

    function test_collectFeesHarvestRedeem() public {
        _accrueFees(id);
        (address[] memory tokens, uint256[] memory due) = vault.harvestable();
        uint256[] memory owed = pools.earned(id, address(vault));
        assertTrue(vault.collectFees());
        _assertZero(pools.earned(id, address(vault)), "collected");
        uint256 total;
        for (uint256 i; i < 2; i++) {
            assertEq(tokens[i], list[i]);
            assertEq(due[i], owed[i], "harvestable = earned while nothing is held");
            total += owed[i];
        }
        SmokeStrategy strat = SmokeStrategy(vault.strategy());
        (uint256 outputReceived,) = vault.harvest("");
        assertEq(outputReceived, total);
        assertEq(vault.rewardOwed(), total);
        for (uint256 i; i < 2; i++) {
            assertEq(strat.received(list[i]), owed[i], "strategy pulled it all");
            assertEq(ERC20(list[i]).allowance(address(vault), address(strat)), 0, "V6");
        }
        _assertZero(_balances(list, address(vault)), "nothing left");
        vm.warp(block.timestamp + 1 days);
        vm.prank(bob);
        (uint256 assets, uint256 paid) = vault.redeemAndClaim(BOB_SHARES, bob);
        assertEq(assets, BOB_SHARES);
        assertApproxEqAbs(paid, total * 400 / 1000, 1e6, "Bob's part of the stream");
    }

    function test_harvestMaxAmountsAndFloor() public {
        _accrueFees(id);
        vault.collectFees();
        uint256[] memory owed = _balances(list, address(vault));
        uint256[] memory maxAmounts = new uint256[](2);
        maxAmounts[1] = owed[1] / 2;
        vault.setMinHarvestShares(type(uint256).max);
        vm.expectRevert(IndexYieldVault.BelowMinHarvest.selector);
        vault.harvest(maxAmounts, "");
        vault.setMinHarvestShares(1);
        vault.harvest(maxAmounts, "");
        assertEq(ERC20(list[0]).balanceOf(address(vault)), owed[0], "skipped");
        assertEq(ERC20(list[1]).balanceOf(address(vault)), owed[1] - owed[1] / 2, "partial");
        vm.expectRevert(IndexYieldVault.LengthMismatch.selector);
        vault.harvest(new uint256[](1), "");
    }

    /// `outputToken` that is also a fee token is streamed directly and never handed over.
    function test_outputTokenAsFeeToken() public {
        IndexYieldVault v = _vault(id, list[1]);
        share.approve(address(v), type(uint256).max);
        v.seed(1000e18, bob);
        _accrueFees(id);
        uint256[] memory owed = pools.earned(id, address(v));
        (, uint256[] memory due) = v.harvestable();
        assertEq(due[1], 0, "not harvestable");
        (uint256 outputReceived,) = v.harvest("");
        SmokeStrategy strat = SmokeStrategy(v.strategy());
        assertEq(strat.received(list[1]), 0, "outputToken never reaches the strategy");
        assertEq(strat.received(list[0]), owed[0]);
        assertEq(outputReceived, owed[0]);
        assertEq(v.rewardOwed(), owed[0] + owed[1], "collected output booked into the stream");
        assertGe(ERC20(list[1]).balanceOf(address(v)), v.rewardOwed(), "V4");
    }

    /// Seed is strict too: fees earned on shares donated before the seed belong to the vault,
    /// so while one of them cannot be paid the seed reverts.
    function test_strictSeedRevertsWhilePaused() public {
        IndexYieldVault v = _vault(id, address(out));
        share.transfer(address(v), 100e18);
        _accrueFees(id);
        uint256[] memory owed = pools.earned(id, address(v));
        PoolsToken(list[0]).setMode(PoolsToken.Mode.Paused);
        share.approve(address(v), type(uint256).max);
        vm.expectRevert(IndexYieldVault.CollectFailed.selector);
        v.seed(1000e18, bob);
        PoolsToken(list[0]).setMode(PoolsToken.Mode.Normal);
        v.seed(1000e18, bob);
        assertEq(_balances(list, address(v))[0], owed[0], "collected before the pull");
        assertEq(_balances(list, address(v))[1], owed[1], "collected before the pull");
        assertEq(v.principalShares(), 1000e18, "donated shares are not principal");
    }

    /// V-L2: a fee token whose `balanceOf` costs over 60,000 gas is still harvested.
    function test_harvestTokenWithCostlyBalanceOf() public {
        address plain = _tokens(1)[0];
        address heavy = address(new HeavyBalanceToken());
        address[] memory pair = new address[](2);
        pair[0] = plain < heavy ? plain : heavy;
        pair[1] = plain < heavy ? heavy : plain;
        uint256 heavyId = _createPool(pair, _equalWeights(2), FEE);
        IndexYieldVault v = _vault(heavyId, address(out));
        _fill(heavyId, v);
        _accrueFees(heavyId);
        uint256 owed = pools.earned(heavyId, address(v))[plain < heavy ? 1 : 0];
        assertGt(owed, 0, "earned on the costly token");
        (, uint256[] memory due) = v.harvestable();
        assertEq(due[plain < heavy ? 1 : 0], owed, "visible to keepers");
        v.harvest("");
        assertEq(SmokeStrategy(v.strategy()).received(heavy), owed, "its fees are harvested");
        assertEq(ERC20(heavy).balanceOf(address(v)), 0);
    }

    function test_constructorRefusesNestedPoolAndShareOutput() public {
        uint256 outer = _nestedPool(id);
        SmokeStrategy nested = new SmokeStrategy(address(_share(outer)), address(out));
        IndexYieldVault.Config memory cfg = _config(outer, address(nested));
        vm.expectRevert(IndexYieldVault.NestedPool.selector);
        new IndexYieldVault(cfg);

        SmokeStrategy shareOut = new SmokeStrategy(address(share), address(_share(outer)));
        cfg = _config(id, address(shareOut));
        vm.expectRevert(IndexYieldVault.ShareAsOutput.selector);
        new IndexYieldVault(cfg);
        SmokeStrategy selfOut = new SmokeStrategy(address(share), address(share));
        cfg = _config(id, address(selfOut));
        vm.expectRevert(IndexYieldVault.ShareAsOutput.selector);
        new IndexYieldVault(cfg);
    }

    function test_factory() public {
        IndexYieldVaultFactory factory = new IndexYieldVaultFactory(pools);
        SmokeStrategy strat = new SmokeStrategy(address(share), address(out));
        address v = factory.createVault(_config(id, address(strat)));
        assertTrue(factory.isVault(v));
        assertEq(address(IndexYieldVault(v).pools()), address(pools));
        assertEq(IndexYieldVault(v).poolId(), id);

        FakeShare fake = new FakeShare(address(pools));
        SmokeStrategy fakeStrat = new SmokeStrategy(address(fake), address(out));
        IndexYieldVault.Config memory cfg = _config(id, address(fakeStrat));
        cfg.indexPool = address(fake);
        vm.expectRevert(IndexYieldVaultFactory.UnknownIndexPool.selector);
        factory.createVault(cfg);
    }

    /// Optional pools resolve on the strategy's own singleton; a foreign share is refused.
    function test_strategyPoolIds() public {
        address second = address(_share(_pool(2)));
        FlatOracle oracle = new FlatOracle();
        IndexPoolAccumulationStrategy strat = new IndexPoolAccumulationStrategy(
            address(share),
            oracle,
            500,
            address(out),
            list[0],
            second,
            ISwapAdapter(address(0)),
            ""
        );
        assertEq(strat.poolId(), id);
        assertEq(strat.targetPoolId(), pools.idOf(second));
        address fake = address(new FakeShare(address(pools)));
        vm.expectRevert(BaseAccumulationStrategy.UnknownPool.selector);
        new IndexPoolAccumulationStrategy(
            address(share),
            oracle,
            500,
            address(out),
            list[0],
            fake,
            ISwapAdapter(address(0)),
            ""
        );
    }

    /// A real strategy harvesting from fee tokens: target is pool token 0, so token 0 fees are
    /// streamed directly and token 1 fees are pulled and swapped on the pool.
    function test_indexPoolAccumulationStrategyHarvest() public {
        IndexPoolAccumulationStrategy strat = new IndexPoolAccumulationStrategy(
            address(share),
            new FlatOracle(),
            500,
            list[0],
            address(0),
            address(0),
            ISwapAdapter(address(0)),
            ""
        );
        IndexYieldVault v = new IndexYieldVault(_config(id, address(strat)));
        strat.bindVault(address(v));
        share.approve(address(v), type(uint256).max);
        v.seed(1000e18, bob);
        _accrueFees(id);
        uint256[] memory owed = pools.earned(id, address(v));
        (uint256 outputReceived,) = v.harvest("");
        assertGt(outputReceived, owed[1] * 95 / 100, "token 1 fees swapped under the floor");
        assertEq(v.rewardOwed(), owed[0] + outputReceived);
        _assertZero(_balances(list, address(strat)), "strategy keeps nothing");
        assertEq(ERC20(list[1]).allowance(address(v), address(strat)), 0, "V6");
        assertEq(ERC20(list[1]).balanceOf(address(v)), 0);
    }
}

/// @notice Zap join and exit with fees, plain and nested.
contract PortZapTest is PortWorld {
    IndexPoolZap internal zap;
    PoolsWrappedNative internal wnative;
    address internal receiver = makeAddr("receiver");

    function setUp() public override {
        super.setUp();
        wnative = new PoolsWrappedNative();
        zap = new IndexPoolZap(pools, IZapVaultFactory(address(0)), address(wnative));
    }

    function _assertZapClean(uint256 poolId_) internal view {
        address[] memory fees = pools.feeTokens(poolId_);
        _assertZero(_balances(fees, address(zap)), "zap holds no token");
        _assertZero(pools.earned(poolId_, address(zap)), "zap earned is zero");
        assertEq(_share(poolId_).balanceOf(address(zap)), 0, "zap holds no share");
    }

    function test_zapJoinThenExitPaysFees() public {
        uint256 id = _pool(2);
        address[] memory list = pools.tokens(id);
        ERC20 share = _share(id);
        _fund(alice, list, 1e30);
        vm.startPrank(alice);
        ERC20(list[0]).approve(address(zap), type(uint256).max);
        uint256 shares =
            zap.zapJoin(address(share), list[0], 1000e18, new uint256[](0), 0, alice, FAR);
        vm.stopPrank();
        _assertZero(pools.earned(id, alice), "fresh shares carry nothing");
        _assertZapClean(id);

        _accrueFees(id);
        uint256[] memory owed = pools.earned(id, alice);
        assertGt(owed[0], 0);
        uint256 quote = zap.quoteZapExit(address(share), shares, list[0]);
        vm.startPrank(alice);
        share.approve(address(zap), shares);
        uint256 amountOut = zap.zapExit(address(share), shares, list[0], 0, receiver, FAR);
        vm.stopPrank();
        assertGe(amountOut, quote + owed[0], "the fees are paid out with the exit");
        assertEq(ERC20(list[0]).balanceOf(receiver), amountOut);
        _assertZero(pools.earned(id, alice), "Alice's fees went with her shares");
        _assertZapClean(id);
    }

    /// Addendum 5: an exit from an outer pool pays the inner-token fees to the receiver and
    /// leaves nothing on the zap, on either pool.
    function test_zapNestedExit() public {
        uint256 inner = _pool(2);
        uint256 outer = _nestedPool(inner);
        address[] memory innerTokens = pools.tokens(inner);
        ERC20 outerShare = _share(outer);
        outerShare.transfer(alice, 1e21);
        _accrueFees(outer);
        _accrueFees(inner);
        _donateAll(inner, innerTokens, 1000e18);
        vm.warp(block.timestamp + 1 hours);
        address[] memory fees = pools.feeTokens(outer);
        assertEq(fees.length, 4, "share, token, two inner tokens");
        uint256[] memory owed = pools.earned(outer, alice);
        assertGt(owed[2], 0, "inner token fee");
        assertGt(owed[3], 0, "inner token fee");

        address plain = _plainToken(outer, address(_share(inner)));
        vm.startPrank(alice);
        outerShare.approve(address(zap), 1e21);
        uint256 amountOut = zap.zapExit(address(outerShare), 1e21, plain, 0, receiver, FAR);
        vm.stopPrank();
        assertGt(amountOut, 0);
        assertEq(ERC20(fees[2]).balanceOf(receiver), owed[2], "inner fee forwarded raw");
        assertEq(ERC20(fees[3]).balanceOf(receiver), owed[3], "inner fee forwarded raw");
        _assertZapClean(outer);
        _assertZapClean(inner);
    }

    /// `zapDepositVault` mints fresh shares into the vault (no fee travels in), and
    /// `zapRedeemVault` leaves the holder's rewards claimable and the zap clean.
    function test_zapDepositAndRedeemVault() public {
        uint256 id = _pool(2);
        address[] memory list = pools.tokens(id);
        IndexYieldVault v = _vault(id, address(new PoolsToken()));
        _fill(id, v);
        _fund(carol, list, 1e30);
        vm.startPrank(carol);
        ERC20(list[0]).approve(address(zap), type(uint256).max);
        (uint256 idx, uint256 vShares) =
            zap.zapDepositVault(address(v), list[0], 1000e18, new uint256[](0), 1, carol, FAR);
        vm.stopPrank();
        assertEq(vShares, idx, "1:1");
        _assertZero(pools.earned(id, address(v)), "fresh shares brought no fee");
        _assertZapClean(id);

        _accrueFees(id);
        v.harvest("");
        vm.warp(block.timestamp + 1 days);
        uint256 rewards = v.earned(carol);
        assertGt(rewards, 0);
        _accrueFees(id);
        uint256[] memory owed = pools.earned(id, address(v));
        vm.startPrank(carol);
        v.approve(address(zap), vShares);
        (uint256 back, uint256 amountOut) =
            zap.zapRedeemVault(address(v), vShares, list[1], 0, receiver, FAR);
        assertEq(v.claim(), rewards, "rewards stay with Carol");
        vm.stopPrank();
        assertEq(back, idx);
        assertEq(ERC20(list[1]).balanceOf(receiver), amountOut);
        uint256[] memory held = _balances(list, address(v));
        for (uint256 i; i < 2; i++) {
            assertGt(owed[i], 0);
            assertEq(held[i], owed[i], "the vault collected before the shares left");
        }
        _assertZapClean(id);
        assertEq(v.balanceOf(address(zap)), 0);
    }

    /// The swap-and-join entries: an outside token is swapped into a pool token through an
    /// adapter, then joined, directly or into a vault.
    function test_zapSwapAndJoinEntries() public {
        uint256 id = _pool(2);
        address[] memory list = pools.tokens(id);
        IndexYieldVault v = _vault(id, address(new PoolsToken()));
        _fill(id, v);
        MintingAdapter adapter = new MintingAdapter();
        PoolsToken outside = new PoolsToken();
        outside.mint(carol, 2000e18);

        IndexPoolZap.SwapZapParams memory p = IndexPoolZap.SwapZapParams({
            target: address(_share(id)),
            adapter: adapter,
            tokenIn: address(outside),
            poolToken: list[0],
            amountIn: 1000e18,
            minPoolTokenOut: 1000e18,
            adapterData: "",
            swapAmounts: new uint256[](0),
            minOut: 1,
            receiver: carol,
            deadline: FAR
        });
        vm.startPrank(carol);
        outside.approve(address(zap), 2000e18);
        uint256 shares = zap.zapSwapAndJoin(p);
        p.target = address(v);
        (uint256 idx, uint256 vShares) = zap.zapSwapAndDepositVault(p);
        vm.stopPrank();

        assertGt(shares, 490e18, "about $1,000 of a $2M pool with 1M shares");
        assertEq(_share(id).balanceOf(carol), shares);
        assertEq(v.balanceOf(carol), vShares);
        assertEq(vShares, idx);
        assertEq(outside.balanceOf(address(zap)), 0);
        assertEq(outside.allowance(address(zap), address(adapter)), 0);
        _assertZapClean(id);
    }

    /// Native gas in and out: join, exit, vault deposit and redeem, and swap-and-join, on a
    /// pool of the wrapped native token.
    function test_zapNativePath() public {
        PoolsToken other = new PoolsToken();
        other.mint(address(this), 1e40);
        wnative.mint(address(this), 1e30);
        address[] memory toks = new address[](2);
        toks[0] = address(wnative);
        toks[1] = address(other);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = START_UNITS;
        amounts[1] = START_UNITS;
        uint256 id = _startPoolOn(pools, toks, _equalWeights(2), amounts, START_SHARES);
        ERC20 share = _share(id);
        IndexYieldVault v = _vault(id, address(new PoolsToken()));
        _fill(id, v);
        vm.deal(carol, 100e18);

        vm.startPrank(carol);
        uint256 shares = zap.zapJoin{ value: 10e18 }(
            address(share), address(0), 10e18, new uint256[](0), 1, carol, FAR
        );
        share.approve(address(zap), shares);
        uint256 before = carol.balance;
        uint256 native = zap.zapExit(address(share), shares, address(0), 9.9e18, carol, FAR);
        assertEq(carol.balance, before + native, "paid in native gas");

        (, uint256 vShares) = zap.zapDepositVault{ value: 10e18 }(
            address(v), address(0), 10e18, new uint256[](0), 1, carol, FAR
        );
        v.approve(address(zap), vShares);
        before = carol.balance;
        (, native) = zap.zapRedeemVault(address(v), vShares, address(0), 9.9e18, carol, FAR);
        assertEq(carol.balance, before + native, "vault exit paid in native gas");
        vm.stopPrank();

        IndexPoolZap.SwapZapParams memory p = IndexPoolZap.SwapZapParams({
            target: address(share),
            adapter: new MintingAdapter(),
            tokenIn: address(0),
            poolToken: address(other),
            amountIn: 10e18,
            minPoolTokenOut: 10e18,
            adapterData: "",
            swapAmounts: new uint256[](0),
            minOut: 1,
            receiver: carol,
            deadline: FAR
        });
        vm.prank(carol);
        assertGt(zap.zapSwapAndJoin{ value: 10e18 }(p), 0);

        assertEq(address(zap).balance, 0, "no native gas left on the zap");
        _assertZapClean(id);
    }

    function _plainToken(uint256 outer, address innerShare) internal view returns (address) {
        address[] memory list = pools.tokens(outer);
        return list[0] == innerShare ? list[1] : list[0];
    }
}

/// @notice Gas behind the vault's collect caps (spec 9, addendum 2) and the liveness bound.
/// Run under `FOUNDRY_PROFILE=amsterdam` for the numbers that set the caps.
contract PortGasTest is PortWorld {
    address internal holder = makeAddr("holder");

    /// Worst state for a holder's collect: it holds none of the tokens, has earned on every
    /// token, and a donation is being released on every token.
    function _worstState(uint256 count) internal returns (uint256 id, address[] memory list) {
        id = _pool(count);
        list = pools.tokens(id);
        _share(id).transfer(holder, START_SHARES / 10);
        _accrueFees(id);
        _donateAll(id, list, 1000e18);
        vm.warp(block.timestamp + 1 hours);
        _accrueFees(id);
        vm.warp(block.timestamp + 1 hours);
    }

    function _probe(uint256 id, address[] memory list, uint256 gas) internal returns (bool ok) {
        uint256 snapshot = vm.snapshotState();
        vm.prank(holder);
        (ok,) = address(pools).call{ gas: gas }(abi.encodeCall(IIndexPools.collect, (id, list)));
        vm.revertToState(snapshot);
    }

    /// The least forwarded gas at which `collect` succeeds, by bisection.
    function _least(uint256 id, address[] memory list) internal returns (uint256 high) {
        uint256 low = 10_000;
        high = 16_000_000;
        assertTrue(_probe(id, list, high), "upper bound passes");
        while (low + 1 < high) {
            uint256 middle = (low + high) / 2;
            if (_probe(id, list, middle)) high = middle;
            else low = middle;
        }
    }

    function _measure(uint256 count) internal returns (uint256 all, uint256 one) {
        (uint256 id, address[] memory list) = _worstState(count);
        all = _least(id, list);
        address[] memory single = new address[](1);
        for (uint256 i; i < count; i++) {
            single[0] = list[i];
            uint256 used = _least(id, single);
            if (used > one) one = used;
        }
    }

    /// Prints the table and holds each cap to at least 1.5 times the measurement.
    function test_measureCollectGas() public {
        (uint256 all2, uint256 one2) = _measure(2);
        (uint256 all8, uint256 one8) = _measure(8);
        console2.log("collect: least forwarded gas that succeeds, worst state (need / cap)");
        console2.log("  all of 2", all2, _capAll(2));
        console2.log("  all of 8", all8, _capAll(8));
        console2.log("  one of 2", one2, _capOne());
        console2.log("  one of 8", one8, _capOne());
        assertGe(_capAll(2) * 2, 3 * all2, "2-token cap at least 1.5x the measurement");
        assertGe(_capAll(8) * 2, 3 * all8, "8-token cap at least 1.5x the measurement");
        assertGe(_capOne() * 2, 3 * one8, "one-token cap at least 1.5x, 8 tokens");
        assertGe(_capOne() * 2, 3 * one2, "one-token cap at least 1.5x, 2 tokens");
    }

    /// The worst state on 8 heavier tokens: `slots` new slots on a first transfer to each
    /// receiver and `gas` burned per transfer, set after the pool is running.
    function _measureHeavy(uint256 slots, uint256 gas)
        internal
        returns (uint256 all, uint256 one)
    {
        address[] memory list = _heavyTokens(8);
        uint256 id = _createPool(list, _equalWeights(8), FEE);
        _share(id).transfer(holder, START_SHARES / 10);
        _accrueFees(id);
        _donateAll(id, list, 1000e18);
        vm.warp(block.timestamp + 1 hours);
        _accrueFees(id);
        vm.warp(block.timestamp + 1 hours);
        _setExtra(list, slots, gas);
        all = _least(id, list);
        address[] memory single = new address[](1);
        for (uint256 i; i < 8; i++) {
            single[0] = list[i];
            uint256 used = _least(id, single);
            if (used > one) one = used;
        }
    }

    /// Heavier real tokens: the all-token cap must survive +300,000 gas per transfer (and so
    /// two extra new slots) on a first-ever collect of 8 tokens with donations releasing.
    function test_measureHeavyCollectGas() public {
        uint256 capAll = _capAll(8);
        uint256 capOne = _capOne();
        console2.log("8 heavier tokens, worst state: need all / need one (caps", capAll, capOne);
        (uint256 all, uint256 one) = _measureHeavy(1, 0);
        console2.log("  +1 new slot per receiver", all, one);
        (uint256 all2, uint256 one2) = _measureHeavy(2, 0);
        console2.log("  +2 new slots per receiver", all2, one2);
        (uint256 all3, uint256 one3) = _measureHeavy(0, 300_000);
        console2.log("  +300,000 gas per transfer", all3, one3);
        (uint256 all4, uint256 one4) = _measureHeavy(0, 400_000);
        console2.log("  +400,000 gas per transfer", all4, one4);
        assertGe(capAll, all2, "all-token try survives two extra slots");
        assertGe(capAll, all3, "all-token try survives +300,000 gas per transfer");
        assertGe(capOne, one, "single try survives one extra slot");
    }

    mapping(uint256 key => uint256) internal scratch;

    /// A vault over 8 heavier tokens in the worst collect state, nothing collected yet.
    function _heavyVault() internal returns (IndexYieldVault v, address[] memory list) {
        list = _heavyTokens(8);
        uint256 id = _createPool(list, _equalWeights(8), FEE);
        v = _vault(id, address(new PoolsToken()));
        _fill(id, v);
        _accrueFees(id);
        _donateAll(id, list, 1000e18);
        vm.warp(block.timestamp + 1 hours);
    }

    /// +1 and +2 new slots per transfer pass the all-token try of a first-ever capped collect.
    function test_heavierTokensPassAllTokenTry() public {
        for (uint256 slots = 1; slots <= 2; slots++) {
            (IndexYieldVault v, address[] memory list) = _heavyVault();
            _setExtra(list, slots, 0);
            assertTrue(v.collectFees(), "all-token try succeeded");
            _assertZero(pools.earned(v.poolId(), address(v)), "everything collected");
        }
    }

    /// Tokens so heavy that even the single tries fail: the capped collect takes nothing, a
    /// strict deposit (all gas) collects everything, and later capped collects succeed.
    function test_singleTriesFailThenStrictDepositCollects() public {
        uint256 before = gasleft();
        scratch[block.timestamp + 7] = 1;
        uint256 slotCost = before - gasleft();
        (IndexYieldVault v, address[] memory list) = _heavyVault();
        uint256 id = v.poolId();
        _setExtra(list, v.COLLECT_GAS_ONE() / slotCost + 1, 0);
        assertFalse(v.collectFees(), "every capped try failed");
        uint256[] memory owed = pools.earned(id, address(v));
        for (uint256 i; i < 8; i++) {
            assertGt(owed[i], 0, "nothing was collected");
        }
        _share(id).transfer(carol, 100e18);
        vm.startPrank(carol);
        _share(id).approve(address(v), 100e18);
        v.deposit(100e18, carol);
        vm.stopPrank();
        // What remains earned is Carol's own fees, which came in with her shares (row 3).
        uint256[] memory held = _balances(list, address(v));
        for (uint256 i; i < 8; i++) {
            assertEq(held[i], owed[i], "strict deposit collected everything owed");
        }
        _accrueFees(id);
        assertTrue(v.collectFees(), "later capped collects succeed");
        _assertZero(pools.earned(id, address(v)), "and collect everything");
    }

    function _capAll(uint256 count) internal returns (uint256) {
        IndexYieldVault v = _vault(_pool(count), address(new PoolsToken()));
        return v.collectGasAll();
    }

    function _capOne() internal returns (uint256) {
        IndexYieldVault v = _vault(_pool(2), address(new PoolsToken()));
        return v.COLLECT_GAS_ONE();
    }

    /// Liveness: with all 8 fee tokens burning gas, a redeem to a first-time receiver still
    /// fits in one transaction, and so does the static bound, all in the worst state (fees
    /// earned and a donation releasing on every token).
    function test_livenessBound8Tokens() public {
        uint256 id = _pool(8);
        address[] memory list = pools.tokens(id);
        IndexYieldVault v = _vault(id, address(new PoolsToken()));
        _fill(id, v);
        _accrueFees(id);
        _donateAll(id, list, 1000e18);
        vm.warp(block.timestamp + 1 hours);
        address fresh = makeAddr("fresh");

        uint256 snapshot = vm.snapshotState();
        uint256 honest = _redeemGas(v, fresh, TX_LIMIT);
        _assertZero(pools.earned(id, address(v)), "8-token capped collect succeeded");
        vm.revertToState(snapshot);
        v.collectFees();
        uint256 rest = _redeemGas(v, fresh, TX_LIMIT);
        vm.revertToState(snapshot);

        for (uint256 i; i < list.length; i++) {
            PoolsToken(list[i]).setMode(PoolsToken.Mode.Burn);
        }
        uint256 burning = _redeemGas(v, fresh, TX_LIMIT);
        uint256 bound = v.collectGasAll() + 8 * v.COLLECT_GAS_ONE() + rest;
        console2.log("redeem gas, 8 tokens, worst state");
        console2.log("  honest (collects all)", honest);
        console2.log("  nothing owed (rest of a redeem)", rest);
        console2.log("  all 8 burning", burning);
        console2.log("  static bound collectGasAll + 8 * ONE + rest", bound);
        assertEq(_share(id).balanceOf(fresh), BOB_SHARES, "redeem went through");
        assertLt(burning, TX_LIMIT, "burning redeem fits");
        assertLt(bound, TX_LIMIT, "liveness bound");
    }

    function _redeemGas(IndexYieldVault v, address to, uint256 gas)
        internal
        returns (uint256 used)
    {
        uint256 start = gasleft();
        vm.prank(bob);
        v.redeem{ gas: gas }(BOB_SHARES, to, bob);
        used = start - gasleft();
    }

    /// The reviewer's state: a stream running from an earlier harvest, fresh `outputToken`
    /// waiting to be booked, fees earned and a donation releasing on every token, an operator
    /// redeeming on an allowance to a first-time receiver, and all 8 fee tokens burning gas.
    function _hardestState() internal returns (IndexYieldVault v, address operator) {
        uint256 id = _pool(8);
        address[] memory list = pools.tokens(id);
        PoolsToken outToken = new PoolsToken();
        v = _vault(id, address(outToken));
        _fill(id, v);
        _accrueFees(id);
        v.harvest("");
        vm.warp(block.timestamp + 1 hours);
        _accrueFees(id);
        _donateAll(id, list, 1000e18);
        vm.warp(block.timestamp + 1 hours);
        outToken.mint(address(v), 1e18);
        operator = makeAddr("operator");
        vm.prank(bob);
        v.approve(operator, BOB_SHARES);
        for (uint256 i; i < list.length; i++) {
            PoolsToken(list[i]).setMode(PoolsToken.Mode.Burn);
        }
    }

    /// Both a direct call and a call through one forwarder fit in the transaction cap with
    /// `SPARE` left over; logs what each used.
    function test_livenessBoundWorstState8Tokens() public {
        uint256 spare = 2_000_000;
        (IndexYieldVault v, address operator) = _hardestState();
        address fresh = makeAddr("fresh");
        uint256 snapshot = vm.snapshotState();

        uint256 start = gasleft();
        vm.prank(operator);
        v.redeem{ gas: TX_LIMIT - spare }(BOB_SHARES, fresh, bob);
        uint256 direct = start - gasleft();
        assertEq(_share(v.poolId()).balanceOf(fresh), BOB_SHARES, "direct redeem");
        vm.revertToState(snapshot);

        start = gasleft();
        vm.prank(bob);
        v.redeemAndClaim{ gas: TX_LIMIT - spare }(BOB_SHARES, fresh);
        uint256 andClaim = start - gasleft();
        vm.revertToState(snapshot);

        Forwarder hop = new Forwarder();
        vm.prank(bob);
        v.approve(address(hop), BOB_SHARES);
        bytes memory data = abi.encodeCall(IndexYieldVault.redeem, (BOB_SHARES, fresh, bob));
        start = gasleft();
        bool ok = hop.forward{ gas: TX_LIMIT - 21_000 - spare }(address(v), data);
        uint256 forwarded = start - gasleft();
        assertTrue(ok, "forwarded redeem");
        assertEq(_share(v.poolId()).balanceOf(fresh), BOB_SHARES, "forwarded redeem");
        console2.log("worst state, 8 tokens all burning: gas used");
        console2.log("  redeem by operator", direct);
        console2.log("  redeemAndClaim", andClaim);
        console2.log("  redeem through forwarder", forwarded);
    }

    /// The least gas an honest redeem needs in the worst collect state: the capped try must
    /// see `collectGasAll * 64 / 63 + margin` before it forwards.
    function _honestMinimum(uint256 count) internal returns (uint256 high) {
        uint256 id = _pool(count);
        IndexYieldVault v = _vault(id, address(new PoolsToken()));
        _fill(id, v);
        _accrueFees(id);
        _donateAll(id, pools.tokens(id), 1000e18);
        vm.warp(block.timestamp + 1 hours);
        bytes memory data =
            abi.encodeCall(IndexYieldVault.redeem, (BOB_SHARES, makeAddr("fresh"), bob));
        uint256 low = 100_000;
        high = TX_LIMIT;
        while (low + 1 < high) {
            uint256 middle = (low + high) / 2;
            uint256 snapshot = vm.snapshotState();
            vm.prank(bob);
            (bool ok,) = address(v).call{ gas: middle }(data);
            vm.revertToState(snapshot);
            if (ok) high = middle;
            else low = middle;
        }
    }

    function test_honestRedeemMinimumGas() public {
        uint256 two = _honestMinimum(2);
        uint256 eight = _honestMinimum(8);
        console2.log("honest redeem, least gas that succeeds: 2 tokens", two, "8 tokens", eight);
    }
}
