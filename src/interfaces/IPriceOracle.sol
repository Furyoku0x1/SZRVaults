// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Chain-agnostic USD price and cross-quote oracle used by all `SZRVaults` strategies and
/// lending routers across any EVM chain (Chainlink / API3 / RedStone, ERC-4626 share rates, or
/// Elysium / HyperCore read precompiles).
interface IPriceOracle {
    /// @notice USD price of 1 whole unit of `token`, scaled to 18 decimals (WAD).
    function priceUsd(address token) external view returns (uint256);

    /// @notice USD value of raw `amount` of `token`, scaled to 18 decimals (WAD).
    function valueUsd(address token, uint256 amount) external view returns (uint256);

    /// @notice Raw units of `tokenOut` equal in oracle USD value to `amountIn` of `tokenIn`.
    function quoteOut(address tokenIn, uint256 amountIn, address tokenOut)
        external
        view
        returns (uint256);
}
