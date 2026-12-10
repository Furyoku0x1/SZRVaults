// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import {
    IForecastButterfly,
    IForecastCommon,
    IForecastLongVol247
} from "../../src/interfaces/IForecast.sol";
import { IForecastExecutionLane } from "../../src/interfaces/IForecastExecutionLane.sol";
import { ISwapAdapter } from "../../src/interfaces/ISwapAdapter.sol";
import { ForecastBaseLane } from "../../src/options/ForecastBaseLane.sol";
import { ChainlinkOracle } from "../../src/oracles/ChainlinkOracle.sol";
import { ForecastMultiStrategy } from "../../src/strategies/ForecastMultiStrategy.sol";
import { ForecastSingleStrategy } from "../../src/strategies/ForecastSingleStrategy.sol";
import { IndexYieldVault } from "../../src/vault/IndexYieldVault.sol";
import { IndexYieldVaultFactory } from "../../src/vault/IndexYieldVaultFactory.sol";
import { PoolsWorld } from "../utils/PoolsWorld.sol";

/// @notice Live Base mainnet (`chain ID 8453`) fork rehearsal against Forecast Protocol's
/// canonical immutable kernels (`https://forecastprotocol.xyz/docs/contracts`), gated on
/// `BASE_RPC_URL`. The `IndexPools` singleton is deployed on the fork, with a live-token pool.
contract BaseForecastForkTest is PoolsWorld {
    using SafeTransferLib for address;

    address internal constant BASE_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant BASE_WETH = 0x4200000000000000000000000000000000000006;
    address internal constant LONG_VOL_247 = 0x924457D991A8CDc350AC07eb753bFcac0BB2B5cE;
    address internal constant LONG_VOL_MKT_HOURS = 0x69e52e36Da9Db6F2FdDD3271cABcdd82D4023A13;
    address internal constant SHORT_VOL_BUTTERFLY = 0xC2Fe50704d0A2a61f5f4734DeF932ebd5B43f64E;
    address internal constant FORECAST_VAULT = 0x3C7831639c353B1355a53E4A94Ec298D6C17B651;
    address internal constant CURATOR = address(0xC001);

    uint256 internal id;

    function test_baseLiveForecastSingleAndMultiFork() public {
        string memory rpc = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        assertEq(block.chainid, 8_453);

        // Verify canonical Base USDC & listed market counts on all 3 immutable Forecast kernels.
        assertEq(IForecastCommon(LONG_VOL_247).usdc(), BASE_USDC);
        assertEq(IForecastCommon(LONG_VOL_MKT_HOURS).usdc(), BASE_USDC);
        assertEq(IForecastCommon(SHORT_VOL_BUTTERFLY).usdc(), BASE_USDC);
        assertGt(IForecastCommon(LONG_VOL_247).marketCount(), 0);
        assertGt(IForecastCommon(SHORT_VOL_BUTTERFLY).marketCount(), 0);

        // Stand up the IndexPools singleton, a USDC / WETH pool and a ChainlinkOracle on Base.
        _useFreshSingleton();
        (ERC20 pool, IndexYieldVaultFactory vf, ChainlinkOracle oracle) =
            _setupBasePoolAndOracle();

        // 1. ForecastSingleStrategy targeting live 24/7 crypto market #1 (Straddle!).
        _testLiveSingleStraddle(vf, pool, oracle);

        // 2. ForecastMultiStrategy targeting BOTH live 24/7 crypto + live Short Vol Butterfly!
        IForecastButterfly.Market memory bm = IForecastButterfly(SHORT_VOL_BUTTERFLY).market(1);
        uint32 flyLife = bm.lmin > 60 ? bm.lmin : 60;
        uint64 flyBand = bm.bmin * 2;
        _testLiveMultiKernel(vf, pool, oracle, flyLife, flyBand);
    }

    function _testLiveSingleStraddle(
        IndexYieldVaultFactory vf,
        ERC20 pool,
        ChainlinkOracle oracle
    ) internal {
        ForecastBaseLane lane1 = new ForecastBaseLane(BASE_USDC);
        ForecastSingleStrategy single = new ForecastSingleStrategy(
            ForecastSingleStrategy.SingleConfig({
                indexPool: address(pool),
                oracle: oracle,
                maxSlippageBps: 500,
                curator: CURATOR,
                lane: lane1,
                market: IForecastExecutionLane.MarketRef({
                    kind: IForecastExecutionLane.KernelKind.LONG_VOL_247,
                    kernel: LONG_VOL_247,
                    marketId: 1
                }),
                instrument: IForecastExecutionLane.Instrument.STRADDLE,
                rewardToken: BASE_USDC,
                spotSwapPool: address(0),
                spotSwapAdapter: ISwapAdapter(address(0)),
                swapRoute: "",
                lifetime: 300,
                band: 0,
                tradeFractionBps: 5_000,
                minTradeFeeUsdc: 5e6,
                maxTradeFeeUsdc: 500e6,
                profitSkimBps: 5_000,
                minSkimUsdc: 5e6,
                minSalePriceWad: 0.9e18,
                sweepBountyBps: 50,
                actionCooldown: 10
            })
        );
        lane1.bindStrategy(address(single));
        IndexYieldVault v1 =
            _seedVault(vf, pool, address(single), "Base Forecast Straddle", "svFC");

        _payVault(address(v1), id, 1.05e18);
        v1.harvest("");
        assertGt(IForecastCommon(LONG_VOL_247).cashOf(address(lane1)), 0);

        // Autonomous roll opens a live Straddle on Base Forecast 24/7 kernel with exact 512-bit
        // sizing!
        (bytes32 longId, bytes32 shortId, uint96 feePaid) = single.roll();
        assertGt(feePaid, 0);
        assertEq(IForecastLongVol247(LONG_VOL_247).position(longId).owner, address(lane1));
        assertEq(IForecastLongVol247(LONG_VOL_247).position(shortId).owner, address(lane1));
    }

    function _testLiveMultiKernel(
        IndexYieldVaultFactory vf,
        ERC20 pool,
        ChainlinkOracle oracle,
        uint32 flyLife,
        uint64 flyBand
    ) internal {
        ForecastBaseLane lane2 = new ForecastBaseLane(BASE_USDC);
        IForecastExecutionLane.MarketRef[] memory mkts =
            new IForecastExecutionLane.MarketRef[](2);
        mkts[0] = IForecastExecutionLane.MarketRef({
            kind: IForecastExecutionLane.KernelKind.LONG_VOL_247,
            kernel: LONG_VOL_247,
            marketId: 1
        });
        mkts[1] = IForecastExecutionLane.MarketRef({
            kind: IForecastExecutionLane.KernelKind.SHORT_VOL_BUTTERFLY,
            kernel: SHORT_VOL_BUTTERFLY,
            marketId: 1
        });

        ForecastMultiStrategy multi = new ForecastMultiStrategy(
            ForecastMultiStrategy.MultiConfig({
                indexPool: address(pool),
                oracle: oracle,
                maxSlippageBps: 500,
                curator: CURATOR,
                lane: lane2,
                markets: mkts,
                rewardToken: BASE_USDC,
                spotSwapPool: address(0),
                spotSwapAdapter: ISwapAdapter(address(0)),
                swapRoute: "",
                minLifetime: 30,
                maxLifetime: 7_200,
                minBandWad: flyBand,
                maxTradeBps: 5_000,
                minTradeFeeUsdc: 5e6,
                maxTradeFeeUsdc: 500e6,
                profitSkimBps: 5_000,
                minSkimUsdc: 5e6,
                minSalePriceWad: 0.9e18,
                sweepBountyBps: 50,
                actionCooldown: 10
            })
        );
        lane2.bindStrategy(address(multi));
        IndexYieldVault v2 =
            _seedVault(vf, pool, address(multi), "Base Forecast Multi", "svFCM");

        _payVault(address(v2), id, 1.1e18);
        v2.harvest("");

        // Curator reallocates live Base USDC from 24/7 kernel -> Butterfly kernel and opens a live
        // Butterfly ticket with exact 512-bit win!
        vm.startPrank(CURATOR);
        multi.reallocateCash(LONG_VOL_247, SHORT_VOL_BUTTERFLY, 100e6);
        (bytes32 flyId,) = multi.openPosition(
            1, IForecastExecutionLane.Instrument.BUTTERFLY, 20e6, flyLife, flyBand
        );
        // Also approve an ERC-1271 sale to Forecast's live POL Vault and verify `isValidSignature`.
        (, bytes32 digest) =
            multi.approveInsideSale(1, FORECAST_VAULT, 0.92e18, block.timestamp + 1 hours);
        vm.stopPrank();
        assertEq(IForecastButterfly(SHORT_VOL_BUTTERFLY).position(flyId).owner, address(lane2));
        assertTrue(lane2.validateTicket(mkts[1], flyLife, flyBand));
        _checkLiveNonceScheme(multi, lane2, digest);
    }

    /// The sale is revoked by digest with its low nonce, and withdrawals (which count from
    /// 2^255, out of order) keep working on that live kernel before and after the revoke.
    function _checkLiveNonceScheme(
        ForecastMultiStrategy multi,
        ForecastBaseLane lane2,
        bytes32 digest
    ) internal {
        assertEq(lane2.isValidSignature(digest, ""), bytes4(0x1626ba7e));
        vm.startPrank(CURATOR);
        multi.returnBudget(SHORT_VOL_BUTTERFLY, 10e6, "");
        multi.revokeInsideSale(digest);
        multi.returnBudget(SHORT_VOL_BUTTERFLY, 10e6, "");
        multi.reallocateCash(SHORT_VOL_BUTTERFLY, LONG_VOL_247, 10e6);
        vm.stopPrank();
        assertEq(lane2.isValidSignature(digest, ""), bytes4(0xffffffff));
        assertEq(SafeTransferLib.balanceOf(BASE_USDC, address(multi)), 0);
    }

    function _setupBasePoolAndOracle()
        internal
        returns (ERC20 pool, IndexYieldVaultFactory vf, ChainlinkOracle oracle)
    {
        address[] memory toks = new address[](2);
        toks[0] = BASE_USDC;
        toks[1] = BASE_WETH;
        uint256[] memory weights = new uint256[](2);
        weights[0] = 0.5e18;
        weights[1] = 0.5e18;
        // $100k each side at $3,000 / WETH, the oracle's fixed price.
        uint256[] memory initBals = new uint256[](2);
        initBals[0] = 100_000e6;
        initBals[1] = uint256(100_000e18) / 3_000;
        // More than the pool, so this contract also funds the yield.
        deal(BASE_USDC, address(this), 200_000e6);
        deal(BASE_WETH, address(this), 100e18);
        id = _startPoolOn(pools, toks, weights, initBals, 100_000e18);
        pool = _share(id);
        vf = new IndexYieldVaultFactory(pools);

        oracle = new ChainlinkOracle(address(this));
        oracle.setFixedFeed(BASE_USDC, 1e18);
        oracle.setFixedFeed(BASE_WETH, 3_000e18);
    }

    function _seedVault(
        IndexYieldVaultFactory vf,
        ERC20 pool,
        address strat,
        string memory name,
        string memory sym
    ) internal returns (IndexYieldVault vault) {
        vault = IndexYieldVault(
            vf.createVault(
                IndexYieldVault.Config({
                    name: name,
                    symbol: sym,
                    indexPool: address(pool),
                    strategy: strat,
                    curator: CURATOR,
                    rewardPeriod: 1 days,
                    feeBps: 500,
                    keeperBountyBps: 50,
                    minHarvestShares: 0
                })
            )
        );
        ForecastSingleStrategy(strat).bindVault(address(vault));
        pool.transfer(CURATOR, 20_000e18);
        vm.startPrank(CURATOR);
        pool.approve(address(vault), 20_000e18);
        vault.seed(20_000e18, CURATOR);
        vm.stopPrank();
    }
}
