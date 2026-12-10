// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { HyperCoreOracle } from "../../src/elysium/HyperCoreOracle.sol";
import { ISwapAdapter } from "../../src/interfaces/ISwapAdapter.sol";
import { HyperCorePrecompiles } from "../../src/elysium/HyperCorePrecompiles.sol";
import {
    IndexPoolAccumulationStrategy
} from "../../src/strategies/IndexPoolAccumulationStrategy.sol";
import { IndexYieldVault } from "../../src/vault/IndexYieldVault.sol";
import { IndexYieldVaultFactory } from "../../src/vault/IndexYieldVaultFactory.sol";
import { IndexPoolZap, IZapVaultFactory } from "../../src/zap/IndexPoolZap.sol";
import { PoolsWorld } from "../utils/PoolsWorld.sol";

/// @notice Rehearsal fork test against Elysium (`chain ID 99901`), gated on `ELYSIUM_RPC_URL`.
/// @dev Skips cleanly when `ELYSIUM_RPC_URL` is unset. Uses live Elysium `WHYPE`, `USDC`, and
/// live Protos soft precompile (`spotPx` / `oraclePx`) reads on mainnet. The `IndexPools`
/// singleton is deployed on the fork, with a live-token pool.
contract ElysiumVaultForkTest is PoolsWorld {
    address internal constant ELYSIUM_WHYPE = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;
    address internal constant ELYSIUM_USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address internal constant PROTOS_ORACLE_PX = 0x76eF0814190aE2fbF5AE4af980Ef3B6491000807;
    address internal constant PROTOS_SPOT_PX = 0xDc2C2fCc1477D3a0bd04d6833F47a35ADA000808;

    function test_elysiumForkVaultAndOracleRehearsal() public {
        string memory rpc = vm.envOr("ELYSIUM_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        assertEq(block.chainid, 99_901);

        HyperCoreOracle oracle = new HyperCoreOracle(
            address(this),
            HyperCorePrecompiles.MARK_PX,
            PROTOS_ORACLE_PX,
            PROTOS_SPOT_PX,
            HyperCorePrecompiles.BBO
        );
        oracle.setFixedFeed(ELYSIUM_USDC, 1e18);
        oracle.setFeed(ELYSIUM_WHYPE, HyperCoreOracle.FeedKind.SPOT_PX, 107, 6, 0);
        uint256 liveHypePx = oracle.priceUsd(ELYSIUM_WHYPE);
        assertGt(liveHypePx, 1e18);

        _useFreshSingleton();
        (uint256 id, ERC20 pool, IndexYieldVaultFactory vaultFactory) =
            _setupLivePool(liveHypePx);
        IndexPoolAccumulationStrategy strat = new IndexPoolAccumulationStrategy(
            address(pool),
            oracle,
            100,
            ELYSIUM_WHYPE,
            address(0),
            address(0),
            ISwapAdapter(address(0)),
            ""
        );
        IndexYieldVault.Config memory cfg = IndexYieldVault.Config({
            name: "Elysium HYPE Yield Vault",
            symbol: "syHYPE",
            indexPool: address(pool),
            strategy: address(strat),
            curator: address(this),
            rewardPeriod: 1 days,
            feeBps: 0,
            keeperBountyBps: 50,
            minHarvestShares: 1e15
        });
        IndexYieldVault vault = IndexYieldVault(vaultFactory.createVault(cfg));
        strat.bindVault(address(vault));

        pool.approve(address(vault), 10_000e18);
        vault.seed(10_000e18, address(this));

        // The yield 10% growth gave: WHYPE fees stream directly (WHYPE is the output), USDC
        // fees are swapped to WHYPE on the pool by the strategy.
        _payVault(address(vault), id, 1.1e18);
        (uint256 outReceived,) = vault.harvest("");
        assertGt(outReceived, 0);
        assertGt(vault.rewardOwed(), 180e18);

        _rehearseNativeHypeZap(vaultFactory, vault);
    }

    function _setupLivePool(uint256 liveHypePx)
        internal
        returns (uint256 id, ERC20 pool, IndexYieldVaultFactory vaultFactory)
    {
        address[] memory toks = new address[](2);
        toks[0] = ELYSIUM_USDC;
        toks[1] = ELYSIUM_WHYPE;
        uint256[] memory wts = new uint256[](2);
        wts[0] = 0.5e18;
        wts[1] = 0.5e18;
        // Ten times the mock's depth, at the same value per share: the real pool prices the
        // strategy's USDC -> WHYPE swap with impact, which a 10%-of-the-pool vault would push
        // past the 100 bps oracle floor (checked on a local replica).
        uint256[] memory bals = new uint256[](2);
        bals[0] = 100_000 * liveHypePx / 1e12;
        bals[1] = 100_000e18;

        // Twice the pool, so this contract also funds the yield.
        deal(ELYSIUM_USDC, address(this), 2 * bals[0]);
        deal(ELYSIUM_WHYPE, address(this), 2 * bals[1]);
        id = _startPoolOn(pools, toks, wts, bals, 1_000_000e18);
        pool = _share(id);
        vaultFactory = new IndexYieldVaultFactory(pools);
    }

    function _rehearseNativeHypeZap(IndexYieldVaultFactory vaultFactory, IndexYieldVault vault)
        internal
    {
        IndexPoolZap zap =
            new IndexPoolZap(pools, IZapVaultFactory(address(vaultFactory)), ELYSIUM_WHYPE);
        address user = address(0xA11CE);
        vm.deal(user, 10e18);
        uint256[] memory autoSplit = new uint256[](0);
        vm.startPrank(user);
        (, uint256 vShares) = zap.zapDepositVault{ value: 10e18 }(
            address(vault), address(0), 10e18, autoSplit, 1, user, block.timestamp
        );
        vault.approve(address(zap), vShares);
        (, uint256 hypeBack) = zap.zapRedeemVault(
            address(vault), vShares, address(0), 9.5e18, user, block.timestamp
        );
        vm.stopPrank();
        assertGt(hypeBack, 9.5e18);
        assertEq(address(zap).balance, 0);
    }
}
