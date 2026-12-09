// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { HyperCoreOracle } from "../../src/elysium/HyperCoreOracle.sol";
import { ISwapAdapter } from "../../src/interfaces/ISwapAdapter.sol";
import { HyperCorePrecompiles } from "../../src/elysium/HyperCorePrecompiles.sol";
import {
    IndexPoolAccumulationStrategy
} from "../../src/strategies/IndexPoolAccumulationStrategy.sol";
import { IndexYieldVault } from "../../src/vault/IndexYieldVault.sol";
import { IndexYieldVaultFactory } from "../../src/vault/IndexYieldVaultFactory.sol";
import { IndexPoolZap, IZapVaultFactory } from "../../src/zap/IndexPoolZap.sol";
import { MockIndexPool, MockIndexPoolFactory } from "../mocks/MockIndexPool.sol";

/// @notice Rehearsal fork test against Elysium (`chain ID 99901`), gated on `ELYSIUM_RPC_URL`.
/// @dev Skips cleanly when `ELYSIUM_RPC_URL` is unset. Uses live Elysium `WHYPE`, `USDC`, and
/// live Protos soft precompile (`spotPx` / `oraclePx`) reads on mainnet.
contract ElysiumVaultForkTest is Test {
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

        (
            MockIndexPool pool,
            MockIndexPoolFactory poolFactory,
            IndexYieldVaultFactory vaultFactory
        ) = _setupLivePool(liveHypePx);
        IndexPoolAccumulationStrategy strat = new IndexPoolAccumulationStrategy(
            address(pool),
            oracle,
            100,
            ELYSIUM_WHYPE,
            address(0),
            address(0),
            ISwapAdapter(address(0))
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

        pool.setGrowthIndex(1.1e18);
        (uint256 harvested, uint256 outReceived,) = vault.harvest("");
        assertGt(harvested, 0);
        assertGt(outReceived, 180e18);

        _rehearseNativeHypeZap(poolFactory, vaultFactory, vault);
    }

    function _setupLivePool(uint256 liveHypePx)
        internal
        returns (
            MockIndexPool pool,
            MockIndexPoolFactory poolFactory,
            IndexYieldVaultFactory vaultFactory
        )
    {
        address[] memory toks = new address[](2);
        toks[0] = ELYSIUM_USDC;
        toks[1] = ELYSIUM_WHYPE;
        uint256[] memory wts = new uint256[](2);
        wts[0] = 0.5e18;
        wts[1] = 0.5e18;
        uint256[] memory bals = new uint256[](2);
        bals[0] = 10_000 * liveHypePx / 1e12;
        bals[1] = 10_000e18;

        pool = new MockIndexPool(toks, wts, bals, 100_000e18, 3e15);
        deal(ELYSIUM_USDC, address(pool), bals[0]);
        deal(ELYSIUM_WHYPE, address(pool), bals[1]);
        pool.setRefPrice(ELYSIUM_USDC, 1e18);
        pool.setRefPrice(ELYSIUM_WHYPE, liveHypePx);

        poolFactory = new MockIndexPoolFactory();
        poolFactory.registerPool(address(pool), true);
        vaultFactory = new IndexYieldVaultFactory(poolFactory);
    }

    function _rehearseNativeHypeZap(
        MockIndexPoolFactory poolFactory,
        IndexYieldVaultFactory vaultFactory,
        IndexYieldVault vault
    ) internal {
        IndexPoolZap zap = new IndexPoolZap(
            poolFactory, IZapVaultFactory(address(vaultFactory)), ELYSIUM_WHYPE
        );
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
