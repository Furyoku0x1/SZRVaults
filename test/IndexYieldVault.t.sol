// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IndexPoolsAux } from "szr/index/pools/IndexPoolsAux.sol";
import { IIndexPools } from "../src/interfaces/IIndexPools.sol";
import { IYieldStrategy } from "../src/interfaces/IYieldStrategy.sol";
import { IndexYieldVault } from "../src/vault/IndexYieldVault.sol";
import { IndexYieldVaultFactory } from "../src/vault/IndexYieldVaultFactory.sol";
import { FakeShare } from "./PortSmoke.t.sol";
import { MockERC20 } from "./mocks/MockERC20.sol";
import { PoolsToken, PoolsWorld } from "./utils/PoolsWorld.sol";

/// @notice Minimal deterministic strategy for testing `IndexYieldVault` accounting in
/// isolation: pulls every approved fee token and mints `sum(amounts) * rateWad` of
/// `outputToken` to the vault.
contract StubYieldStrategy is IYieldStrategy {
    using SafeTransferLib for address;

    address public immutable indexPool;
    address public immutable outputToken;
    address public vault;
    uint256 public rateWad = 1e18;
    bool public shouldRevert;
    /// Fee tokens pulled from the vault, all harvests together.
    mapping(address token => uint256) public received;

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

    function executeHarvest(
        address[] calldata tokens,
        uint256[] calldata amounts,
        bytes calldata
    ) external returns (uint256 outputAmount) {
        if (shouldRevert) revert("broken");
        uint256 total;
        for (uint256 i; i < tokens.length; i++) {
            if (amounts[i] == 0) continue;
            tokens[i].safeTransferFrom(vault, address(this), amounts[i]);
            received[tokens[i]] += amounts[i];
            total += amounts[i];
        }
        outputAmount = FixedPointMathLib.mulWad(total, rateWad);
        if (outputAmount != 0) MockERC20(outputToken).mint(vault, outputAmount);
    }
}

/// @notice `IndexYieldVault` on the real `IndexPools` singleton: yield is the swap fees the
/// vault collects, handed to a stub strategy, streamed in `rewardTok`.
contract IndexYieldVaultTest is PoolsWorld {
    using FixedPointMathLib for uint256;

    uint256 internal constant TX_LIMIT = 16_777_216;

    uint256 internal id;
    address[] internal list;
    ERC20 internal share;
    MockERC20 internal rewardTok;
    IndexYieldVaultFactory internal vaultFactory;
    StubYieldStrategy internal strategy;
    IndexYieldVault internal vault;

    address internal curator = address(0xC0FFEE);
    address internal alice = address(0xA11CE);
    address internal bob = address(0xB0B);
    address internal keeper = address(0xBEEF);

    function setUp() public virtual override {
        super.setUp();
        id = _pool(2);
        list = pools.tokens(id);
        share = _share(id);
        rewardTok = new MockERC20("Reward", "RWD", 18);
        vaultFactory = new IndexYieldVaultFactory(pools);
        strategy = new StubYieldStrategy(address(share), address(rewardTok));

        IndexYieldVault.Config memory cfg = IndexYieldVault.Config({
            name: "SZR Yield Vault",
            symbol: "syIDX",
            indexPool: address(share),
            strategy: address(strategy),
            curator: curator,
            rewardPeriod: 3 days,
            feeBps: 1_000, // 10%
            keeperBountyBps: 100, // 1%
            minHarvestShares: 1e15
        });
        vault = IndexYieldVault(vaultFactory.createVault(cfg));
        strategy.bindVault(address(vault));

        // Every holder gets its shares before any fee, so all it earns comes after.
        share.transfer(curator, 10_000e18);
        share.transfer(alice, 100_000e18);
        share.transfer(bob, 100_000e18);

        vm.startPrank(curator);
        share.approve(address(vault), type(uint256).max);
        vault.seed(1_000e18, curator);
        vm.stopPrank();
    }

    function test_factoryRejectsUnknownPool() public {
        // A share that names this singleton but is none of its pools.
        FakeShare fake = new FakeShare(address(pools));
        StubYieldStrategy fakeStrat = new StubYieldStrategy(address(fake), address(rewardTok));
        IndexYieldVault.Config memory cfg = _config(address(fake), address(fakeStrat));
        vm.expectRevert(IndexYieldVaultFactory.UnknownIndexPool.selector);
        vaultFactory.createVault(cfg);

        // A real share of a different singleton (S14).
        IIndexPools other = _deploySingleton();
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = START_UNITS;
        amounts[1] = START_UNITS;
        uint256 foreignId = _startPoolOn(other, list, _equalWeights(2), amounts, START_SHARES);
        address foreign = IndexPoolsAux(address(other)).pool(foreignId).share;
        assertEq(pools.idOf(foreign), 0, "not a pool of this singleton");
        StubYieldStrategy foreignStrat = new StubYieldStrategy(foreign, address(rewardTok));
        cfg = _config(foreign, address(foreignStrat));
        vm.expectRevert(IndexYieldVaultFactory.UnknownIndexPool.selector);
        vaultFactory.createVault(cfg);
    }

    function test_bobDepositAfterGrowthProtectsBobsPrincipal() public {
        _deposit(alice, 9_000e18);

        // Fees accrue before Bob joins and before any harvest.
        _accrueFees(id);
        uint256[] memory owed = pools.earned(id, address(vault));
        // Bob collects his own fees first (decision 4), then deposits 10,000 index shares.
        _collectOwn(bob);
        uint256[] memory bobTokens = _feeBalances(bob);
        uint256 bobShares = _deposit(bob, 10_000e18);

        // The deposit collected the vault's fees before Bob's shares arrived, and his shares
        // brought none.
        _assertEqArr(_feeBalances(address(vault)), owed, "collected before the pull");
        _assertZero(pools.earned(id, address(vault)), "nothing earned after the deposit");

        // Harvest hands over only the pre-Bob fees, never Bob's principal.
        vm.prank(keeper);
        vault.harvest("");
        for (uint256 i; i < list.length; i++) {
            assertGt(owed[i], 0);
            assertEq(strategy.received(list[i]), owed[i], "only the pre-Bob fees");
        }

        // Bob immediately redeems and gets his 10,000 index shares back exactly.
        vm.prank(bob);
        uint256 bobOut = vault.redeem(bobShares, bob, bob);
        assertEq(bobOut, 10_000e18);
        assertEq(share.balanceOf(bob), 100_000e18);
        _assertEqArr(_feeBalances(bob), bobTokens, "Bob took no fee token");
        _assertZero(pools.earned(id, bob), "nor any earned");
    }

    function test_streamingBlocksFlashDepositAndSplitsProRata() public {
        _deposit(alice, 9_000e18);

        _accrueFees(id);
        uint256 total = _sum(pools.earned(id, address(vault)));
        vm.prank(keeper);
        (uint256 received, uint256 keeperPaid) = vault.harvest("");

        assertGt(received, 0);
        assertEq(received, total, "every collected fee was handed over");
        assertEq(keeperPaid, received * 100 / 10_000);
        assertEq(rewardTok.balanceOf(keeper), keeperPaid);
        _assertNoAllowance();

        uint256 netAfterKeeper = received - keeperPaid;
        uint256 expectedFee = netAfterKeeper * 1_000 / 10_000;
        assertEq(vault.feeOwed(), expectedFee);

        // Flash depositor Bob deposits right after harvest and redeems in the same timestamp:
        // no reward and no fee token.
        _collectOwn(bob);
        uint256[] memory bobTokens = _feeBalances(bob);
        vm.startPrank(bob);
        share.approve(address(vault), 10_000e18);
        uint256 bobShares = vault.deposit(10_000e18, bob);
        vault.redeem(bobShares, bob, bob);
        assertEq(vault.claim(), 0);
        vm.stopPrank();
        _assertEqArr(_feeBalances(bob), bobTokens, "flash deposit took no fee token");
        _assertZero(pools.earned(id, bob), "nor any earned");
        assertEq(share.balanceOf(bob), 100_000e18);

        // Advance the full 3-day reward period: Alice gets ~90% of streamed rewards, curator ~10%.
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
        uint256 aliceShares = _deposit(alice, 9_000e18);

        _accrueFees(id);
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
        assertEq(assetsOut, aliceShares / 2);
        assertEq(rewardOut, bobEarned);
        assertEq(rewardTok.balanceOf(bob), bobEarned);
    }

    /// Deposits paused, strategy broken, a fee token that cannot be paid (the port's
    /// "unreadable pool") and then one that burns all its gas: withdrawals still work.
    function test_withdrawalLivenessWhenPausedOrPoolUnreadableOrStrategyBroken() public {
        uint256 shares = _deposit(alice, 5_000e18);
        _accrueFees(id);

        vm.prank(curator);
        vault.setDepositsPaused(true);
        strategy.setShouldRevert(true);
        PoolsToken(list[0]).setMode(PoolsToken.Mode.Paused);

        // Deposits are blocked
        vm.startPrank(bob);
        share.approve(address(vault), 1_000e18);
        vm.expectRevert(IndexYieldVault.DepositsPaused.selector);
        vault.deposit(1_000e18, bob);
        vm.stopPrank();
        vm.prank(keeper);
        vm.expectRevert(bytes("broken"));
        vault.harvest("");

        // Alice can STILL withdraw her principal without error
        vm.prank(alice);
        uint256 out = vault.redeem(shares / 2, alice, alice);
        assertEq(out, shares / 2);

        PoolsToken(list[0]).setMode(PoolsToken.Mode.Normal);
        _accrueFees(id);
        PoolsToken(list[1]).setMode(PoolsToken.Mode.Burn);
        uint256 rest = vault.balanceOf(alice);
        vm.prank(alice);
        out = vault.redeem{ gas: TX_LIMIT }(rest, alice, alice);
        assertEq(out, rest);
        assertEq(share.balanceOf(alice), 100_000e18, "all principal back");
        assertEq(pools.earned(id, address(vault))[0], 0, "the honest token was collected");
    }

    function testFuzz_depositGrowWithdrawPreservesInvariant(
        uint96 depAlice,
        uint96 depBob,
        uint8 rounds
    ) public {
        uint256 aIn = bound(uint256(depAlice), 1e15, 50_000e18);
        uint256 bIn = bound(uint256(depBob), 1e15, 50_000e18);
        uint256 n = bound(uint256(rounds), 1, 4);

        uint256 aShares = _deposit(alice, aIn);
        for (uint256 i; i < n; i++) {
            _accrueFees(id);
        }

        // Bob deposits after the fees and immediately redeems: exactly his shares back.
        _collectOwn(bob);
        uint256 bShares = _deposit(bob, bIn);
        vm.prank(bob);
        uint256 bOut = vault.redeem(bShares, bob, bob);
        assertEq(bOut, bIn);

        // Alice's principal is untouched by the fees and by Bob.
        vm.prank(alice);
        uint256 aOut = vault.redeem(aShares, alice, alice);
        assertEq(aOut, aIn);

        assertEq(vault.principalShares(), vault.totalSupply(), "V1");
        assertGe(share.balanceOf(address(vault)), vault.principalShares(), "V1");
        _assertZero(pools.earned(id, address(vault)), "V2");
    }

    /// V3: deposit then redeem in one block gains nothing, whatever the vault holds: fees
    /// uncollected, fees collected but not harvested, and a live reward stream. A depositor who
    /// did not collect first can only lose his own fees (S10), never gain.
    function testFuzz_flashDepositThenRedeemGainsNothing(
        uint96 rawAmount,
        bool collectFirst,
        bool harvested
    ) public {
        uint256 amount = bound(uint256(rawAmount), 1, 100_000e18);
        _deposit(alice, 9_000e18);
        _accrueFees(id);
        if (harvested) vault.harvest("");
        _accrueFees(id);
        vault.collectFees();
        _accrueFees(id);
        if (collectFirst) _collectOwn(bob);

        uint256[] memory before = _feesOf(bob);
        uint256 rewardBefore = rewardTok.balanceOf(bob);
        vm.startPrank(bob);
        share.approve(address(vault), amount);
        uint256 got = vault.deposit(amount, bob);
        uint256 back = vault.redeem(got, bob, bob);
        vault.claim();
        vm.stopPrank();

        assertEq(back, amount, "principal back exactly");
        assertEq(rewardTok.balanceOf(bob), rewardBefore, "no reward");
        uint256[] memory after_ = _feesOf(bob);
        for (uint256 i; i < list.length; i++) {
            assertLe(after_[i], before[i], "no fee token gained");
            if (collectFirst) assertEq(after_[i], before[i], "and none lost");
        }
        _assertZero(pools.earned(id, address(vault)), "V2");
    }

    /// S4: whatever gas a caller supplies, a redeem either reverts or collects first; it never
    /// lets the shares leave with the vault's fees attached.
    function testFuzz_starvedRedeemNeverTakesRawFees(uint256 rawGas) public {
        uint256 gas = bound(rawGas, 30_000, 4_000_000);
        // Bob puts all his shares in, so any fee he is owed afterwards came from the vault.
        _collectOwn(bob);
        uint256 bobShares = _deposit(bob, 100_000e18);
        _accrueFees(id);
        uint256[] memory owed = pools.earned(id, address(vault));
        uint256[] memory bobTokens = _feeBalances(bob);

        vm.prank(bob);
        (bool ok,) = address(vault).call{ gas: gas }(
            abi.encodeCall(IndexYieldVault.redeem, (bobShares, bob, bob))
        );
        _assertZero(pools.earned(id, bob), "no fee traveled with the shares");
        _assertEqArr(_feeBalances(bob), bobTokens, "and none was paid to Bob");
        if (ok) {
            _assertZero(pools.earned(id, address(vault)), "the vault collected first");
            _assertEqArr(_feeBalances(address(vault)), owed, "to the unit");
        } else {
            _assertEqArr(pools.earned(id, address(vault)), owed, "nothing moved");
        }

        uint256 cap = vault.collectGasAll();
        vm.prank(bob);
        vm.expectRevert(IndexYieldVault.InsufficientGas.selector);
        vault.redeem{ gas: cap }(bobShares, bob, bob);
    }

    /// Spec 2.4: a fee token sent to the vault is harvested and streamed; index shares sent to
    /// the vault are not principal and cannot be withdrawn, though their fees go to holders.
    function test_donatedFeeTokenIsHarvestedAndDonatedSharesAreNotPrincipal() public {
        _deposit(alice, 9_000e18);
        share.transfer(address(vault), 500e18);
        assertEq(vault.principalShares(), 10_000e18, "donated shares are not principal");
        assertEq(vault.totalAssets(), 10_000e18);
        assertEq(vault.totalSupply(), 10_000e18);

        _accrueFees(id);
        uint256[] memory owed = pools.earned(id, address(vault));
        PoolsToken(list[0]).mint(address(vault), 7e18);
        (address[] memory tokens, uint256[] memory due) = vault.harvestable();
        assertEq(tokens[0], list[0]);
        assertEq(due[0], owed[0] + 7e18, "harvestable counts the donation");
        (uint256 received,) = vault.harvest("");
        assertEq(strategy.received(list[0]), owed[0] + 7e18, "donated fee token harvested");
        assertEq(received, owed[0] + owed[1] + 7e18);

        // Everyone leaves; the donated shares stay behind, beside the dead shares.
        uint256 aliceShares = vault.balanceOf(alice);
        vm.prank(alice);
        vault.redeem(aliceShares, alice, alice);
        uint256 curatorShares = vault.balanceOf(curator);
        vm.prank(curator);
        vault.redeem(curatorShares, curator, curator);
        assertEq(vault.principalShares(), vault.DEAD_SHARES());
        assertEq(share.balanceOf(address(vault)), vault.DEAD_SHARES() + 500e18);
        assertEq(vault.maxWithdraw(alice), 0);
    }

    /// `minHarvestShares` is the pool-share worth of what is handed over,
    /// `sum(amount_i * weight_i / balance_i) * supply`, enforced to the unit, also on a partial
    /// harvest through `maxAmounts`; what is not handed over stays for the next harvest.
    function test_harvestFloorAndPartialHarvest() public {
        _deposit(alice, 9_000e18);
        _accrueFees(id);
        assertTrue(vault.collectFees());
        uint256[] memory held = _feeBalances(address(vault));
        uint256[] memory weights = pools.weights(id);
        assertEq(weights[0] + weights[1], 1e18, "weights are WAD fractions");

        uint256[] memory maxAmounts = new uint256[](2);
        maxAmounts[0] = held[0] / 3;
        uint256 worth = _worth(maxAmounts);
        assertGt(worth, 0);
        vm.prank(curator);
        vault.setMinHarvestShares(worth + 1);
        vm.expectRevert(IndexYieldVault.BelowMinHarvest.selector);
        vault.harvest(maxAmounts, "");
        vm.prank(curator);
        vault.setMinHarvestShares(worth);
        (uint256 received,) = vault.harvest(maxAmounts, "");

        assertEq(received, held[0] / 3, "only what maxAmounts allowed");
        assertEq(ERC20(list[0]).balanceOf(address(vault)), held[0] - held[0] / 3, "rest kept");
        assertEq(ERC20(list[1]).balanceOf(address(vault)), held[1], "skipped token kept");
        _assertNoAllowance();

        vm.expectRevert(IndexYieldVault.NothingToHarvest.selector);
        vault.harvest(new uint256[](2), "");
        vm.expectRevert(IndexYieldVault.LengthMismatch.selector);
        vault.harvest(new uint256[](3), "");

        // The next harvest takes the rest.
        vm.prank(curator);
        vault.setMinHarvestShares(0);
        vault.harvest("");
        _assertZero(_feeBalances(address(vault)), "all handed over");
        assertEq(strategy.received(list[0]), held[0]);
        assertEq(strategy.received(list[1]), held[1]);
    }

    // ---------------------------------------------------------------- helpers

    function _config(address indexPool, address strat)
        internal
        view
        returns (IndexYieldVault.Config memory)
    {
        return IndexYieldVault.Config({
            name: "Other",
            symbol: "OTH",
            indexPool: indexPool,
            strategy: strat,
            curator: curator,
            rewardPeriod: 3 days,
            feeBps: 0,
            keeperBountyBps: 0,
            minHarvestShares: 0
        });
    }

    function _deposit(address who, uint256 amount) internal returns (uint256 shares) {
        vm.startPrank(who);
        share.approve(address(vault), amount);
        shares = vault.deposit(amount, who);
        vm.stopPrank();
    }

    function _collectOwn(address who) internal {
        vm.prank(who);
        pools.collect(id, list);
    }

    function _worth(uint256[] memory amounts) internal view returns (uint256 worth) {
        uint256[] memory weights = pools.weights(id);
        uint256[] memory bals = pools.balances(id);
        uint256 supply = pools.totalSupply(id);
        for (uint256 i; i < amounts.length; i++) {
            worth += amounts[i].fullMulDiv(weights[i] * supply, bals[i] * 1e18);
        }
    }

    function _feeBalances(address who) internal view returns (uint256[] memory amounts) {
        amounts = new uint256[](list.length);
        for (uint256 i; i < list.length; i++) {
            amounts[i] = ERC20(list[i]).balanceOf(who);
        }
    }

    /// Balance plus uncollected fees, per fee token.
    function _feesOf(address who) internal view returns (uint256[] memory amounts) {
        amounts = _feeBalances(who);
        uint256[] memory owed = pools.earned(id, who);
        for (uint256 i; i < list.length; i++) {
            amounts[i] += owed[i];
        }
    }

    function _assertNoAllowance() internal view {
        for (uint256 i; i < list.length; i++) {
            assertEq(ERC20(list[i]).allowance(address(vault), address(strategy)), 0, "V6");
        }
    }

    function _sum(uint256[] memory amounts) internal pure returns (uint256 total) {
        for (uint256 i; i < amounts.length; i++) {
            total += amounts[i];
        }
    }

    function _assertZero(uint256[] memory amounts, string memory what) internal pure {
        for (uint256 i; i < amounts.length; i++) {
            assertEq(amounts[i], 0, what);
        }
    }

    function _assertEqArr(uint256[] memory a, uint256[] memory b, string memory what)
        internal
        pure
    {
        assertEq(a.length, b.length, what);
        for (uint256 i; i < a.length; i++) {
            assertEq(a[i], b[i], what);
        }
    }
}
