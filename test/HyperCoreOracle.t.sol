// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { HyperCoreOracle } from "../src/elysium/HyperCoreOracle.sol";
import { HyperCorePrecompiles } from "../src/elysium/HyperCorePrecompiles.sol";
import { MockERC20 } from "./mocks/MockERC20.sol";
import {
    MockBboPrecompile,
    MockEmptyPrecompile,
    MockUint64Precompile
} from "./mocks/MockHyperCorePrecompiles.sol";

contract HyperCoreOracleTest is Test {
    HyperCoreOracle internal oracle;
    MockUint64Precompile internal markMock;
    MockUint64Precompile internal oracleMock;
    MockUint64Precompile internal spotMock;
    MockBboPrecompile internal bboMock;

    MockERC20 internal usdc;
    MockERC20 internal whype;
    MockERC20 internal ubtc;
    MockERC20 internal kntq;

    address internal admin = address(0xA11CE);

    function setUp() public {
        markMock = new MockUint64Precompile();
        oracleMock = new MockUint64Precompile();
        spotMock = new MockUint64Precompile();
        bboMock = new MockBboPrecompile();

        vm.etch(HyperCorePrecompiles.MARK_PX, address(markMock).code);
        vm.etch(HyperCorePrecompiles.ORACLE_PX, address(oracleMock).code);
        vm.etch(HyperCorePrecompiles.SPOT_PX, address(spotMock).code);
        vm.etch(HyperCorePrecompiles.BBO, address(bboMock).code);

        oracle = new HyperCoreOracle(admin, address(0), address(0), address(0), address(0));

        usdc = new MockERC20("USD Coin", "USDC", 6);
        whype = new MockERC20("Wrapped HYPE", "WHYPE", 18);
        ubtc = new MockERC20("Unit BTC", "UBTC", 8);
        kntq = new MockERC20("Kinetiq", "KNTQ", 18);

        vm.startPrank(admin);
        oracle.setFixedFeed(address(usdc), 1e18);
        // Spot HYPE price scaled by 10^6 (e.g. $62.50 => 62_500_000)
        oracle.setFeed(address(whype), HyperCoreOracle.FeedKind.SPOT_PX, 107, 6, 0);
        // Perp BTC oracle price scaled by 10^1 (e.g. $95,000.5 => 950_005)
        oracle.setFeed(address(ubtc), HyperCoreOracle.FeedKind.ORACLE_PX, 0, 1, 0);
        // BBO mid for KNTQ scaled by 10^6 with max 2% spread
        oracle.setFeed(address(kntq), HyperCoreOracle.FeedKind.BBO_MID, 42, 6, 200);
        vm.stopPrank();

        MockUint64Precompile(HyperCorePrecompiles.SPOT_PX).setPrice(107, 62_500_000);
        MockUint64Precompile(HyperCorePrecompiles.ORACLE_PX).setPrice(0, 950_005);
        MockBboPrecompile(HyperCorePrecompiles.BBO).setBbo(42, 1_990_000, 2_010_000);
    }

    function test_pricesAndCrossQuotes() public view {
        assertEq(oracle.priceUsd(address(usdc)), 1e18);
        assertEq(oracle.priceUsd(address(whype)), 62.5e18);
        assertEq(oracle.priceUsd(address(ubtc)), 95_000.5e18);
        assertEq(oracle.priceUsd(address(kntq)), 2e18);

        assertEq(oracle.valueUsd(address(usdc), 250e6), 250e18);
        assertEq(oracle.valueUsd(address(whype), 4e18), 250e18);
        assertEq(oracle.quoteOut(address(usdc), 625e6, address(whype)), 10e18);
        assertEq(oracle.quoteOut(address(whype), 2e18, address(usdc)), 125e6);
        assertEq(oracle.quoteOut(address(ubtc), 1e8, address(usdc)), 95_000_500_000);
    }

    function test_revertsOnEmptyPrecompileReturn() public {
        MockEmptyPrecompile empty = new MockEmptyPrecompile();
        HyperCoreOracle shimOracle = new HyperCoreOracle(
            admin, address(empty), address(empty), address(empty), address(empty)
        );
        vm.prank(admin);
        shimOracle.setFeed(address(whype), HyperCoreOracle.FeedKind.SPOT_PX, 107, 6, 0);

        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCorePrecompiles.PrecompileCallFailed.selector, address(empty)
            )
        );
        shimOracle.priceUsd(address(whype));
    }

    function test_bboChecksCrossedAndWideSpread() public {
        MockBboPrecompile(HyperCorePrecompiles.BBO).setBbo(42, 2_100_000, 2_000_000);
        vm.expectRevert(HyperCoreOracle.CrossedBook.selector);
        oracle.priceUsd(address(kntq));

        // 5% spread exceeds 200 bps cap
        MockBboPrecompile(HyperCorePrecompiles.BBO).setBbo(42, 1_900_000, 2_000_000);
        vm.expectRevert(HyperCoreOracle.SpreadTooWide.selector);
        oracle.priceUsd(address(kntq));
    }

    function test_shimMigrationAndOneWaySwitchToNative() public {
        MockUint64Precompile shimSpot = new MockUint64Precompile();
        shimSpot.setPrice(107, 50_000_000);

        HyperCoreOracle shimOracle = new HyperCoreOracle(
            admin, address(markMock), address(oracleMock), address(shimSpot), address(bboMock)
        );
        vm.prank(admin);
        shimOracle.setFeed(address(whype), HyperCoreOracle.FeedKind.SPOT_PX, 107, 6, 0);
        assertEq(shimOracle.priceUsd(address(whype)), 50e18);

        vm.prank(admin);
        shimOracle.switchToNative();
        assertTrue(shimOracle.nativeLocked());
        assertEq(shimOracle.priceUsd(address(whype)), 62.5e18);

        vm.prank(admin);
        vm.expectRevert(HyperCoreOracle.AlreadyNative.selector);
        shimOracle.setPrecompileTargets(
            address(markMock), address(oracleMock), address(shimSpot), address(bboMock)
        );
    }

    function test_twoStepAdminTransfer() public {
        address nextAdmin = address(0xB0B);
        vm.prank(admin);
        oracle.nominateAdmin(nextAdmin);

        vm.prank(address(0xCAFE));
        vm.expectRevert(HyperCoreOracle.NotAdmin.selector);
        oracle.acceptAdmin();

        vm.prank(nextAdmin);
        oracle.acceptAdmin();
        assertEq(oracle.admin(), nextAdmin);
    }
}
