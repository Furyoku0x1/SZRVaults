// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ISwapAdapter } from "../../src/interfaces/ISwapAdapter.sol";
import {
    IndexPoolAccumulationStrategy
} from "../../src/strategies/IndexPoolAccumulationStrategy.sol";
import { RouterSwapAdapter } from "../../src/swaps/RouterSwapAdapter.sol";
import { UniswapV3SwapAdapter } from "../../src/swaps/UniswapV3SwapAdapter.sol";
import { IndexYieldVault } from "../../src/vault/IndexYieldVault.sol";
import { IndexPoolZap } from "../../src/zap/IndexPoolZap.sol";
import { MockAggregatorRouter, MockV3Pool, SwapAdaptersTest } from "../SwapAdapters.t.sol";

interface IV3SwapCallback {
    function uniswapV3SwapCallback(int256 amount0, int256 amount1, bytes calldata data) external;
}

/// @notice V3 pool that runs out of liquidity: takes half the input and pays 1 wei.
contract MockDryV3Pool {
    address public immutable tokenOut;

    constructor(address tokenOut_) {
        tokenOut = tokenOut_;
    }

    function swap(address to, bool zeroForOne, int256 amountIn, uint160, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1)
    {
        (bool ok,) = tokenOut.call(abi.encodeWithSignature("transfer(address,uint256)", to, 1));
        require(ok);
        (amount0, amount1) =
            zeroForOne ? (amountIn / 2, int256(-1)) : (int256(-1), amountIn / 2);
        IV3SwapCallback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);
    }
}

/// @notice Regression tests for the audit of commit fb4dba8 (swap route and adapters).
/// @dev Inherits `SwapAdaptersTest` for its fixtures, so that suite's tests run here too.
contract DeltaAuditPoC is SwapAdaptersTest {
    function _route(uint24 fee) internal pure returns (bytes memory) {
        uint24[] memory fees = new uint24[](1);
        fees[0] = fee;
        return abi.encode(fees, new address[](0));
    }

    function _strategy(ISwapAdapter adapter, bytes memory route)
        internal
        returns (IndexPoolAccumulationStrategy)
    {
        return new IndexPoolAccumulationStrategy(
            address(pool), oracle, 100, address(usdg), address(weth), address(0), adapter, route
        );
    }

    /// D-01 fixed: the route is stored at construction, so a harvest caller who opens their own
    /// fee tier priced at the oracle floor cannot send the swap through it.
    function test_D01_harvestCallerCannotChooseRoute() public {
        IndexYieldVault v = _createAndSeedVault(address(_strategy(v3Adapter, _route(500))));
        _accruePoolYield();

        uint256 snap = vm.snapshotState();
        (uint256 fairOut,) = v.harvest("");
        vm.revertToState(snap);

        address attacker = address(0xBAD);
        MockV3Pool own = new MockV3Pool(address(weth), address(usdg), 3_000e18, 1e18, 18, 6);
        own.setSkewBps(80);
        v3Factory.setPool(address(weth), address(usdg), 10_000, address(own));
        usdg.mint(address(own), 1_000_000e6);

        // The old encoding (minOut, swapData) still decodes its first word as minOut; the
        // attacker's route is ignored and the swap goes through the fair pool.
        vm.prank(attacker);
        (uint256 out,) = v.harvest(abi.encode(uint256(0), _route(10_000)));
        assertEq(out, fairOut, "caller route ignored");
        assertEq(weth.balanceOf(address(own)), 0, "attacker pool untouched");
    }

    /// D-01 fixed: a route with no pool, or an adapter that cannot have a fixed route, is
    /// rejected at construction instead of bricking or opening the harvest path.
    function test_D01_constructorRejectsBadRouteAndRouterAdapter() public {
        vm.expectRevert(UniswapV3SwapAdapter.PoolNotFound.selector);
        _strategy(v3Adapter, _route(10_000));

        vm.expectRevert(RouterSwapAdapter.RouteNotFixed.selector);
        _strategy(routerAdapter, _route(500));

        vm.expectRevert(IndexPoolAccumulationStrategy.InvalidRoute.selector);
        _strategy(ISwapAdapter(address(0)), _route(500));
    }

    /// D-14 fixed: the V3 adapter reverts on a partial fill instead of keeping the unspent input.
    function test_D14_v3AdapterRevertsOnPartialFill() public {
        MockDryV3Pool dry = new MockDryV3Pool(address(usdg));
        usdg.mint(address(dry), 1e6);
        v3Factory.setPool(address(weth), address(usdg), 3_000, address(dry));

        weth.mint(alice, 1e18);
        vm.startPrank(alice);
        weth.approve(address(v3Adapter), 1e18);
        vm.expectRevert(UniswapV3SwapAdapter.PartialFill.selector);
        v3Adapter.swap(address(weth), address(usdg), 1e18, 0, alice, _route(3_000));
        vm.stopPrank();
        assertEq(weth.balanceOf(alice), 1e18);
    }

    /// D-14 fixed: input an adapter hands back unspent is returned to the zap caller.
    function test_D14_zapRefundsUnspentInput() public {
        IndexYieldVault v =
            _createAndSeedVault(address(_strategy(ISwapAdapter(address(0)), "")));
        weth.mint(address(aggRouter), 1e18);
        // The router takes 900 of the 1,000 USDC and pays 0.3 WETH.
        bytes memory routerCall = abi.encodeCall(
            MockAggregatorRouter.swapExact,
            (address(usdc), address(weth), 900e6, 0.3e18, address(routerAdapter))
        );

        usdc.mint(alice, 1_000e6);
        vm.startPrank(alice);
        usdc.approve(address(zap), 1_000e6);
        zap.zapSwapAndDepositVault(
            IndexPoolZap.SwapZapParams({
                target: address(v),
                adapter: routerAdapter,
                tokenIn: address(usdc),
                poolToken: address(weth),
                amountIn: 1_000e6,
                minPoolTokenOut: 0.3e18,
                adapterData: abi.encode(address(aggRouter), routerCall),
                swapAmounts: new uint256[](0),
                minOut: 1,
                receiver: alice,
                deadline: block.timestamp
            })
        );
        vm.stopPrank();

        assertEq(usdc.balanceOf(alice), 100e6, "unspent input refunded");
        assertEq(usdc.balanceOf(address(zap)), 0);
        assertGt(v.balanceOf(alice), 0);
    }
}
