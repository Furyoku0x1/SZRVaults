// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { HyperCoreOracle } from "../../src/elysium/HyperCoreOracle.sol";
import { HyperCorePrecompiles } from "../../src/elysium/HyperCorePrecompiles.sol";
import {
    IndexPoolAccumulationStrategy
} from "../../src/strategies/IndexPoolAccumulationStrategy.sol";
import { IndexYieldVault } from "../../src/vault/IndexYieldVault.sol";
import { IndexYieldVaultFactory } from "../../src/vault/IndexYieldVaultFactory.sol";
import { MockUint64Precompile } from "../mocks/MockHyperCorePrecompiles.sol";
import { MockIndexPool, MockIndexPoolFactory } from "../mocks/MockIndexPool.sol";

/// @notice Rehearsal fork test against Elysium (`chain ID 99901`), gated on `ELYSIUM_RPC_URL`.
/// @dev Skips cleanly when `ELYSIUM_RPC_URL` is unset. Uses live Elysium `WHYPE` and `USDC`
/// token contracts from `~/SZR/docs/specs/elysium-launch.md` together with shim precompile
/// targets (until native Elysium HyperCore precompiles activate).
contract ElysiumVaultForkTest is Test {
    address internal constant ELYSIUM_WHYPE = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;
    address internal constant ELYSIUM_USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;

    function test_elysiumForkVaultAndOracleRehearsal() public {
        string memory rpc = vm.envOr("ELYSIUM_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        assertEq(block.chainid, 99_901);

        MockUint64Precompile shimSpot = new MockUint64Precompile();
        shimSpot.setPrice(107, 62_500_000); // $62.50 WHYPE

        HyperCoreOracle oracle = new HyperCoreOracle(
            address(this),
            HyperCorePrecompiles.MARK_PX,
            HyperCorePrecompiles.ORACLE_PX,
            address(shimSpot),
            HyperCorePrecompiles.BBO
        );
        oracle.setFixedFeed(ELYSIUM_USDC, 1e18);
        oracle.setFeed(ELYSIUM_WHYPE, HyperCoreOracle.FeedKind.SPOT_PX, 107, 6, 0);

        address[] memory toks = new address[](2);
        toks[0] = ELYSIUM_USDC;
        toks[1] = ELYSIUM_WHYPE;
        uint256[] memory wts = new uint256[](2);
        wts[0] = 0.5e18;
        wts[1] = 0.5e18;
        uint256[] memory bals = new uint256[](2);
        bals[0] = 625_000e6;
        bals[1] = 10_000e18;

        MockIndexPool pool = new MockIndexPool(toks, wts, bals, 100_000e18, 3e15);
        deal(ELYSIUM_USDC, address(pool), bals[0]);
        deal(ELYSIUM_WHYPE, address(pool), bals[1]);
        pool.setRefPrice(ELYSIUM_USDC, 1e18);
        pool.setRefPrice(ELYSIUM_WHYPE, 62.5e18);

        MockIndexPoolFactory poolFactory = new MockIndexPoolFactory();
        poolFactory.registerPool(address(pool), true);
        IndexYieldVaultFactory vaultFactory = new IndexYieldVaultFactory(poolFactory);

        IndexPoolAccumulationStrategy strat = new IndexPoolAccumulationStrategy(
            address(pool), oracle, 100, ELYSIUM_WHYPE, address(0), address(0)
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
    }
}
