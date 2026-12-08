// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IndexYieldVault } from "../src/vault/IndexYieldVault.sol";
import { IndexYieldVaultFactory } from "../src/vault/IndexYieldVaultFactory.sol";
import { IndexPoolZap, IZapVaultFactory } from "../src/zap/IndexPoolZap.sol";
import { StubYieldStrategy } from "./IndexYieldVault.t.sol";
import { MockERC20 } from "./mocks/MockERC20.sol";
import { MockIndexPool, MockIndexPoolFactory } from "./mocks/MockIndexPool.sol";

contract MockWrappedNative is ERC20 {
    function name() public pure override returns (string memory) {
        return "Wrapped HYPE";
    }

    function symbol() public pure override returns (string memory) {
        return "WHYPE";
    }

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 amount) external {
        _burn(msg.sender, amount);
        SafeTransferLib.safeTransferETH(msg.sender, amount);
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract IndexPoolZapTest is Test {
    MockERC20 internal usdc;
    MockWrappedNative internal whype;
    MockERC20 internal ubtc;
    MockERC20 internal rewardTok;

    MockIndexPool internal pool;
    MockIndexPoolFactory internal poolFactory;
    IndexYieldVaultFactory internal vaultFactory;
    IndexYieldVault internal vault;
    IndexPoolZap internal zap;

    address internal curator = address(0xC0FFEE);
    address internal alice = address(0xA11CE);
    address internal bob = address(0xB0B);

    function setUp() public {
        usdc = new MockERC20("USDC", "USDC", 6);
        whype = new MockWrappedNative();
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

        pool = new MockIndexPool(toks, wts, bals, 1_000_000e18, 3e15);
        usdc.mint(address(pool), bals[0]);
        vm.deal(address(this), 200_000e18);
        whype.deposit{ value: bals[1] }();
        whype.transfer(address(pool), bals[1]);
        ubtc.mint(address(pool), bals[2]);
        pool.setRefPrice(address(usdc), 1e18);
        pool.setRefPrice(address(whype), 50e18);
        pool.setRefPrice(address(ubtc), 100_000e18);

        poolFactory = new MockIndexPoolFactory();
        poolFactory.registerPool(address(pool), true);
        vaultFactory = new IndexYieldVaultFactory(poolFactory);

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

        zap = new IndexPoolZap(
            poolFactory, IZapVaultFactory(address(vaultFactory)), address(whype)
        );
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
        _assertZapClean();

        uint256 quoted = zap.quoteZapExit(address(pool), shares, address(usdc));
        vm.startPrank(alice);
        pool.approve(address(zap), shares);
        uint256 usdcOut =
            zap.zapExit(address(pool), shares, address(usdc), quoted, alice, block.timestamp);
        vm.stopPrank();

        assertEq(usdcOut, quoted);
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
        uint256[] memory custom = new uint256[](3);
        custom[0] = 0; // USDC (self)
        custom[1] = 4_005e6; // swap to WHYPE
        custom[2] = 2_002e6; // swap to UBTC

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

        // Index grows 10%, harvest runs, rewards stream for 1 day
        pool.setGrowthIndex(1.1e18);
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

        vm.deal(alice, 1e18);
        vm.prank(alice);
        (bool ok,) = address(zap).call{ value: 1e18 }("");
        assertFalse(ok);
    }

    function test_zapExitForwardsDustBelowMinTradeInsteadOfReverting() public {
        // Tiny share exit where UBTC exited amount is below MIN_TRADE (1e6 in 18-dec = 1 sat)
        pool.transfer(alice, 1e13);
        vm.startPrank(alice);
        pool.approve(address(zap), 1e13);
        uint256 out = zap.zapExit(address(pool), 1e13, address(usdc), 0, alice, block.timestamp);
        vm.stopPrank();

        assertGt(out, 0);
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

    function _assertZapClean() internal view {
        assertEq(address(zap).balance, 0);
        assertEq(usdc.balanceOf(address(zap)), 0);
        assertEq(whype.balanceOf(address(zap)), 0);
        assertEq(ubtc.balanceOf(address(zap)), 0);
        assertEq(pool.balanceOf(address(zap)), 0);
        assertEq(vault.balanceOf(address(zap)), 0);
        assertEq(usdc.allowance(address(zap), address(pool)), 0);
        assertEq(whype.allowance(address(zap), address(pool)), 0);
        assertEq(ubtc.allowance(address(zap), address(pool)), 0);
        assertEq(pool.allowance(address(zap), address(vault)), 0);
    }
}
