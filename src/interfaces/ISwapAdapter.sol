// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Chain-agnostic external swap adapter for `SZRVaults` strategies and `IndexPoolZap`.
/// @dev Strategies enforce their own immutable `IPriceOracle` slippage floor (`minAmountOut`) and
/// verify actual `tokenOut` balance deltas. The oracle floor alone does not make caller-chosen
/// `swapData` safe: a caller can route through a pool they control and keep the whole slippage
/// allowance. Strategies therefore use a route fixed at construction (`checkRoute`), and only
/// trusted callers (a curator, or a user spending their own funds in the zap) pass `swapData`.
interface ISwapAdapter {
    function swap(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient,
        bytes calldata swapData
    ) external returns (uint256 amountOut);

    /// @notice Reverts unless `swapData` is a fixed route this adapter can execute for the pair
    /// on every call. Strategies store such a route at construction so permissionless callers
    /// never choose where a swap goes. Adapters whose calldata is per-swap always revert.
    function checkRoute(address tokenIn, address tokenOut, bytes calldata swapData)
        external
        view;
}
