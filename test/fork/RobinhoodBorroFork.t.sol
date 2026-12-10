// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IBorroOptionsDesk } from "../../src/interfaces/IBorroOptionsDesk.sol";
import { IMorpho, IMorphoVault } from "../../src/interfaces/IMorpho.sol";
import { ISwapAdapter } from "../../src/interfaces/ISwapAdapter.sol";
import {
    IRepayerVaultFactory,
    MorphoVaultRepayer
} from "../../src/lending/MorphoVaultRepayer.sol";
import { ChainlinkOracle } from "../../src/oracles/ChainlinkOracle.sol";
import { BorroOptionsStrategy } from "../../src/strategies/BorroOptionsStrategy.sol";
import {
    MorphoVaultLendingStrategy
} from "../../src/strategies/MorphoVaultLendingStrategy.sol";
import { IndexYieldVault } from "../../src/vault/IndexYieldVault.sol";
import { IndexYieldVaultFactory } from "../../src/vault/IndexYieldVaultFactory.sol";
import { PoolsWorld } from "../utils/PoolsWorld.sol";

interface ILiveOptionsDeskWriter {
    function postAskWithStock(
        address feed,
        uint64 expiry,
        uint128 strike,
        uint128 units,
        uint128 premium
    ) external returns (uint256 orderId);
}

/// @notice Live fork rehearsal on Robinhood Chain (`chain ID 4663`) against Borro Markets
/// (`https://borro.markets/`) and Morpho Blue, gated on `ROBINHOOD_RPC_URL`. The `IndexPools`
/// singleton is deployed on the fork, with a live-token pool.
contract RobinhoodBorroForkTest is PoolsWorld {
    using SafeTransferLib for address;

    address internal constant MORPHO = 0x9D53d5E3bd5E8d4Cbfa6DB1ca238AEA02E651010;
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant SPY = 0x117cc2133c37B721F49dE2A7a74833232B3B4C0C;
    address internal constant BORRO_BUSDG = 0xF8e0ab443098c0738489B5BAFFbd32A1341F2289;
    address internal constant BORRO_BSPY = 0xC3ED4a5A7dB4102F4Ed37Af26ef0d3f21e2360c1;
    address internal constant LONGBOW_CORE_USDG = 0x026df18fbd2A7639089D0a16293383ec687A5Ca1;
    address internal constant LONGBOW_FRONTIER_USDG =
        0x65dC90cd3a0BCDE967c8AE6019d6790b616E78F7;
    address internal constant SPY_FEED = 0x319724394D3A0e3669269846abE664Cd621f9f6A;
    address internal constant BORRO_SPY_USDG_ORACLE =
        0xac6E0472981877dcebb1527E417b5CB6133721b3;
    address internal constant ADAPTIVE_IRM = 0x2BD3d5965B26B51814AC95127B2b80dD6CcC0fa1;
    address internal constant OPTIONS_DESK = 0x198f8c5b5452eEa09A7b65bc0005B097546099fe;

    uint256 internal id;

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

        // 2. Stand up a USDG / SPY pool on a fresh IndexPools singleton +
        // MorphoVaultLendingStrategy targeting live bUSDG
        (ERC20 pool, IndexYieldVaultFactory vaultFactory, IndexYieldVault vault) =
            _setupBorroVault(oracle, spyPx);

        // 3. Open a live Borro bSPY / USDG loan on Morpho Blue for Alice
        address alice = address(0xA11CE);
        IMorpho.MarketParams memory mp = _openLiveBorroLoan(alice, 50e6);

        // 4. Alice deposits into the vault and stakes in MorphoVaultRepayer -> live bUSDG
        pool.transfer(alice, 9_000e18);
        MorphoVaultRepayer repayer = new MorphoVaultRepayer(
            IMorpho(MORPHO), IRepayerVaultFactory(address(vaultFactory)), ""
        );
        vm.startPrank(alice);
        pool.approve(address(vault), 9_000e18);
        uint256 vShares = vault.deposit(9_000e18, alice);
        repayer.configure(address(vault), mp, alice, BORRO_BUSDG, 50);
        vault.approve(address(repayer), vShares);
        repayer.stake(address(vault), vShares);
        vm.stopPrank();

        // 5. Harvest index yield -> lends into LIVE Borro bUSDG -> repays LIVE Morpho loan!
        _payVault(address(vault), id, 1.1e18);
        (uint256 bUsdgMinted,) = vault.harvest("");
        assertGt(bUsdgMinted, 0);

        vm.warp(block.timestamp + 1 days);
        (uint256 repaid,,) = repayer.repayFor(address(vault), alice);

        bytes32 marketId = keccak256(abi.encode(mp));
        (, uint128 remBorrow,) = IMorpho(MORPHO).position(marketId, alice);
        assertEq(remBorrow, 0);
        assertGe(repaid, 50e6);
        assertGt(BORRO_BUSDG.balanceOf(alice), 0);
    }

    function _setupBorroVault(ChainlinkOracle oracle, uint256 spyPx)
        internal
        returns (ERC20 pool, IndexYieldVaultFactory vaultFactory, IndexYieldVault vault)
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

        _useFreshSingleton();
        // Twice the pool, so this contract also funds the yield.
        deal(USDG, address(this), 2 * bals[0]);
        deal(SPY, address(this), 2 * bals[1]);
        id = _startPoolOn(pools, toks, wts, bals, 1_000_000e18);
        pool = _share(id);
        vaultFactory = new IndexYieldVaultFactory(pools);

        MorphoVaultLendingStrategy strat = new MorphoVaultLendingStrategy(
            address(pool),
            oracle,
            150,
            IMorphoVault(BORRO_BUSDG),
            address(0),
            address(0),
            ISwapAdapter(address(0)),
            "",
            ""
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

    function test_robinhoodBorroOptionsDeskLiveFork() public {
        string memory rpc = vm.envOr("ROBINHOOD_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        assertEq(block.chainid, 4_663);

        ChainlinkOracle oracle = new ChainlinkOracle(address(this));
        oracle.setFixedFeed(USDG, 1e18);
        oracle.setFeed(SPY, SPY_FEED, 7 days);
        uint256 spyPx = oracle.priceUsd(SPY);

        (ERC20 pool, IndexYieldVaultFactory vf) = _deployLivePoolAndFactory(spyPx);
        (BorroOptionsStrategy strat, IndexYieldVault vault) =
            _deployLiveOptionsVault(pool, vf, oracle);

        // Writer posts a live 1-week ~5% OTM SPY Call ask on live Borro OptionsDesk
        uint64 expiry =
            IBorroOptionsDesk(OPTIONS_DESK).expiryAfter(uint64(block.timestamp + 2 days));
        // Round ~105% of spot8 to STRIKE_TICK (2.5e7 = $0.25)
        uint128 strike = uint128(((spyPx / 1e10) * 105 / 100 / 2.5e7) * 2.5e7);
        address writer = address(0x5E11);
        deal(SPY, writer, 1e18);
        vm.startPrank(writer);
        SPY.safeApproveWithRetry(OPTIONS_DESK, 1e18);
        uint256 orderId = ILiveOptionsDeskWriter(OPTIONS_DESK)
            .postAskWithStock(SPY_FEED, expiry, strike, 1e18, 5e6);
        vm.stopPrank();

        // Harvest index yield, then the curator (this contract) buys the LIVE Borro SPY Call
        _payVault(address(vault), id, 1.1e18);
        vault.harvest("");
        strat.buyAsk(orderId, 1e18);

        bytes32 sid = IBorroOptionsDesk(OPTIONS_DESK).seriesIdOf(SPY_FEED, expiry, strike, true);
        assertEq(IBorroOptionsDesk(OPTIONS_DESK).balanceOf(address(strat), uint256(sid)), 1e18);
    }

    function test_robinhoodLongbowCoreAndFrontierWithBuilderCodeFork() public {
        string memory rpc = vm.envOr("ROBINHOOD_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        assertEq(block.chainid, 4_663);

        ChainlinkOracle oracle = new ChainlinkOracle(address(this));
        oracle.setFixedFeed(USDG, 1e18);
        oracle.setFeed(SPY, SPY_FEED, 7 days);
        uint256 spyPx = oracle.priceUsd(SPY);

        (ERC20 pool, IndexYieldVaultFactory vf) = _deployLivePoolAndFactory(spyPx);
        // Harvest into LIVE Longbow Core USDG (lbcoreUSDG) with ERC-8021 builder code "SAZARE"
        MorphoVaultLendingStrategy strat = new MorphoVaultLendingStrategy(
            address(pool),
            oracle,
            150,
            IMorphoVault(LONGBOW_CORE_USDG),
            address(0),
            address(0),
            ISwapAdapter(address(0)),
            "",
            "SAZARE"
        );
        IndexYieldVault vault =
            _deploySeededVault(pool, vf, address(strat), "Longbow Core Vault");

        // Open a live Morpho Blue loan and auto-repay with Longbow Frontier USDG overflow!
        address alice = address(0xA11CE);
        IMorpho.MarketParams memory mp = _openLiveBorroLoan(alice, 40e6);
        pool.transfer(alice, 9_000e18);
        MorphoVaultRepayer repayer = new MorphoVaultRepayer(
            IMorpho(MORPHO), IRepayerVaultFactory(address(vf)), "SAZARE"
        );
        vm.startPrank(alice);
        pool.approve(address(vault), 9_000e18);
        uint256 vShares = vault.deposit(9_000e18, alice);
        repayer.configure(address(vault), mp, alice, LONGBOW_FRONTIER_USDG, 50);
        vault.approve(address(repayer), vShares);
        repayer.stake(address(vault), vShares);
        vm.stopPrank();

        _payVault(address(vault), id, 1.1e18);
        (uint256 lbCoreShares,) = vault.harvest("");
        assertGt(lbCoreShares, 0);

        vm.warp(block.timestamp + 1 days);
        (uint256 repaid,,) = repayer.repayFor(address(vault), alice);
        (, uint128 remBorrow,) = IMorpho(MORPHO).position(keccak256(abi.encode(mp)), alice);
        assertEq(remBorrow, 0);
        assertGe(repaid, 40e6);
        assertGt(LONGBOW_CORE_USDG.balanceOf(alice), 0);
    }

    function _deploySeededVault(
        ERC20 pool,
        IndexYieldVaultFactory vf,
        address strat,
        string memory label
    ) internal returns (IndexYieldVault vault) {
        IndexYieldVault.Config memory cfg = IndexYieldVault.Config({
            name: label,
            symbol: "svLB",
            indexPool: address(pool),
            strategy: strat,
            curator: address(this),
            rewardPeriod: 1 days,
            feeBps: 0,
            keeperBountyBps: 0,
            minHarvestShares: 1e14
        });
        vault = IndexYieldVault(vf.createVault(cfg));
        MorphoVaultLendingStrategy(strat).bindVault(address(vault));
        pool.approve(address(vault), 1_000e18);
        vault.seed(1_000e18, address(this));
    }

    function _deployLivePoolAndFactory(uint256 spyPx)
        internal
        returns (ERC20 pool, IndexYieldVaultFactory vf)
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
        _useFreshSingleton();
        // Twice the pool, so this contract also funds the yield.
        deal(USDG, address(this), 2 * bals[0]);
        deal(SPY, address(this), 2 * bals[1]);
        id = _startPoolOn(pools, toks, wts, bals, 1_000_000e18);
        pool = _share(id);
        vf = new IndexYieldVaultFactory(pools);
    }

    function _deployLiveOptionsVault(
        ERC20 pool,
        IndexYieldVaultFactory vf,
        ChainlinkOracle oracle
    ) internal returns (BorroOptionsStrategy strat, IndexYieldVault vault) {
        BorroOptionsStrategy.OptionsConfig memory cfg = BorroOptionsStrategy.OptionsConfig({
            indexPool: address(pool),
            oracle: oracle,
            maxSlippageBps: 150,
            curator: address(this),
            optionsDesk: IBorroOptionsDesk(OPTIONS_DESK),
            stockFeed: SPY_FEED,
            feedMaxAge: 7 days,
            isCall: true,
            payoutAsShares: false,
            minExpiryBuffer: 1 days,
            maxExpiryHorizon: 21 days,
            minStrikeBps: 10_000,
            maxStrikeBps: 11_500,
            maxPremiumBps: 500,
            claimBountyBps: 50
        });
        strat = new BorroOptionsStrategy(cfg);
        IndexYieldVault.Config memory vCfg = IndexYieldVault.Config({
            name: "Borro SPY Call Yield Vault",
            symbol: "sySPYCall",
            indexPool: address(pool),
            strategy: address(strat),
            curator: address(this),
            rewardPeriod: 1 days,
            feeBps: 0,
            keeperBountyBps: 0,
            minHarvestShares: 1e14
        });
        vault = IndexYieldVault(vf.createVault(vCfg));
        strat.bindVault(address(vault));
        pool.approve(address(vault), 10_000e18);
        vault.seed(10_000e18, address(this));
    }
}
