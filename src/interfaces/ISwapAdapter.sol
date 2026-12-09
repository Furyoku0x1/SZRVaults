// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Chain-agnostic external swap adapter for `SZRVaults` strategies and `IndexPoolZap`.
/// @dev Strategies enforce their own immutable `IPriceOracle` slippage floor (`minAmountOut`) and
/// verify actual `tokenOut` balance deltas, so keepers can supply routing calldata (`swapData`)
/// for Uniswap V3, hookless Uniswap V4, or allowlisted DEX aggregators without custody risk.
interface ISwapAdapter {
    function swap(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient,
        bytes calldata swapData
    ) external returns (uint256 amountOut);
}
