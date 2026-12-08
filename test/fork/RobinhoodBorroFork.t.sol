// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IMorpho, IMorphoVault } from "../../src/interfaces/IMorpho.sol";
import {
    IRepayerVaultFactory,
    MorphoVaultRepayer
} from "../../src/lending/MorphoVaultRepayer.sol";
import { ChainlinkOracle } from "../../src/oracles/ChainlinkOracle.sol";
import {
    MorphoVaultLendingStrategy
} from "../../src/strategies/MorphoVaultLendingStrategy.sol";
import { IndexYieldVault } from "../../src/vault/IndexYieldVault.sol";
import { IndexYieldVaultFactory } from "../../src/vault/IndexYieldVaultFactory.sol";
import { MockIndexPool, MockIndexPoolFactory } from "../mocks/MockIndexPool.sol";

/// @notice Live fork rehearsal on Robinhood Chain (`chain ID 4663`) against Borro Markets
/// (`https://borro.markets/`) and Morpho Blue, gated on `ROBINHOOD_RPC_URL`.
contract RobinhoodBorroForkTest is Test {
    using SafeTransferLib for address;

    address internal constant MORPHO = 0x9D53d5E3bd5E8d4Cbfa6DB1ca238AEA02E651010;
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant SPY = 0x117cc2133c37B721F49dE2A7a74833232B3B4C0C;
    address internal constant BORRO_BUSDG = 0xF8e0ab443098c0738489B5BAFFbd32A1341F2289;
    address internal constant BORRO_BSPY = 0xC3ED4a5A7dB4102F4Ed37Af26ef0d3f21e2360c1;
    address internal constant SPY_FEED = 0x319724394D3A0e3669269846abE664Cd621f9f6A;
    address internal constant BORRO_SPY_USDG_ORACLE =
        0xac6E0472981877dcebb1527E417b5CB6133721b3;
    address internal constant ADAPTIVE_IRM = 0x2BD3d5965B26B51814AC95127B2b80dD6CcC0fa1;

    function test_robinhoodBorroLendingAndSelfRepayFork() public {
        string memory rpc = vm.envOr("ROBINHOOD_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        assertEq(block.chainid, 4_663);

        // 1. Read live Chainlink RHSPY / USD feed via ChainlinkOracle
        ChainlinkOracle oracle = new ChainlinkOracle(address(this));
        oracle.setFixedFeed(USDG, 1e18);
        oracle.setFeed(SPY, SPY_FEED, 7 days);
        uint256 spyPx = oracle.priceUsd(SPY);
        assertGt(spyPx, 100e18);

        // 2. Stand up an IndexPool(USDG, SPY) + MorphoVaultLendingStrategy targeting live bUSDG
        (MockIndexPool pool, IndexYieldVaultFactory vaultFactory, IndexYieldVault vault) =
            _setupBorroVault(oracle, spyPx);

        // 3. Open a live Borro bSPY / USDG loan on Morpho Blue for Alice
        address alice = address(0xA11CE);
        IMorpho.MarketParams memory mp = _openLiveBorroLoan(alice, 50e6);

        // 4. Alice deposits into the vault and stakes in MorphoVaultRepayer -> live bUSDG
        pool.transfer(alice, 9_000e18);
        MorphoVaultRepayer repayer = new MorphoVaultRepayer(
            IMorpho(MORPHO), IRepayerVaultFactory(address(vaultFactory))
        );
        vm.startPrank(alice);
        pool.approve(address(vault), 9_000e18);
        uint256 vShares = vault.deposit(9_000e18, alice);
        repayer.configure(address(vault), mp, alice, BORRO_BUSDG, 50);
        vault.approve(address(repayer), vShares);
        repayer.stake(address(vault), vShares);
        vm.stopPrank();

        // 5. Harvest index yield -> lends into LIVE Borro bUSDG -> repays LIVE Morpho loan!
        pool.setGrowthIndex(1.1e18);
        (, uint256 bUsdgMinted,) = vault.harvest("");
        assertGt(bUsdgMinted, 0);

        vm.warp(block.timestamp + 1 days);
        (uint256 repaid,,) = repayer.repayFor(address(vault), alice);

        bytes32 id = keccak256(abi.encode(mp));
        (, uint128 remBorrow,) = IMorpho(MORPHO).position(id, alice);
        assertEq(remBorrow, 0);
        assertGe(repaid, 50e6);
        assertGt(BORRO_BUSDG.balanceOf(alice), 0);
    }

    function _setupBorroVault(ChainlinkOracle oracle, uint256 spyPx)
        internal
        returns (MockIndexPool pool, IndexYieldVaultFactory vaultFactory, IndexYieldVault vault)
    {
        address[] memory toks = new address[](2);
        toks[0] = USDG;
        toks[1] = SPY;
        uint256[] memory wts = new uint256[](2);
        wts[0] = 0.5e18;
        wts[1] = 0.5e18;
        uint256[] memory bals = new uint256[](2);
        bals[0] = 100 * spyPx / 1e12;
        bals[1] = 100e18;

        pool = new MockIndexPool(toks, wts, bals, 1_000_000e18, 3e15);
        deal(USDG, address(pool), bals[0]);
        deal(SPY, address(pool), bals[1]);
        pool.setRefPrice(USDG, 1e18);
        pool.setRefPrice(SPY, spyPx);

        MockIndexPoolFactory poolFactory = new MockIndexPoolFactory();
        poolFactory.registerPool(address(pool), true);
        vaultFactory = new IndexYieldVaultFactory(poolFactory);

        MorphoVaultLendingStrategy strat = new MorphoVaultLendingStrategy(
            address(pool), oracle, 150, IMorphoVault(BORRO_BUSDG), address(0), address(0)
        );
        IndexYieldVault.Config memory cfg = IndexYieldVault.Config({
            name: "Borro bUSDG Yield Vault",
            symbol: "sybUSDG",
            indexPool: address(pool),
            strategy: address(strat),
            curator: address(this),
            rewardPeriod: 1 days,
            feeBps: 0,
            keeperBountyBps: 0,
            minHarvestShares: 1e14
        });
        vault = IndexYieldVault(vaultFactory.createVault(cfg));
        strat.bindVault(address(vault));
        pool.approve(address(vault), 1_000e18);
        vault.seed(1_000e18, address(this));
    }

    function _openLiveBorroLoan(address alice, uint256 borrowUsdg)
        internal
        returns (IMorpho.MarketParams memory mp)
    {
        mp = IMorpho.MarketParams({
            loanToken: USDG,
            collateralToken: BORRO_BSPY,
            oracle: BORRO_SPY_USDG_ORACLE,
            irm: ADAPTIVE_IRM,
            lltv: 0.625e18
        });
        // Deal SPY, lend into live Borro bSPY vault, post bSPY as collateral on live Morpho Blue
        deal(SPY, alice, 1e18);
        vm.startPrank(alice);
        SPY.safeApproveWithRetry(BORRO_BSPY, 1e18);
        uint256 bSpyShares = IMorphoVault(BORRO_BSPY).deposit(1e18, alice);
        BORRO_BSPY.safeApproveWithRetry(MORPHO, bSpyShares);
        IMorpho(MORPHO).supplyCollateral(mp, bSpyShares, alice, "");
        IMorpho(MORPHO).borrow(mp, borrowUsdg, 0, alice, alice);
        vm.stopPrank();
    }
}
