// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Pluggable yield-accumulation strategy bound to a single `IndexYieldVault`.
/// @dev The vault transfers harvested `indexPool` shares to the strategy before calling
/// `executeHarvest`. The strategy converts those shares into `outputToken` (or a precompile-backed
/// receipt ERC20 representing an asynchronous HyperCore position) and transfers `outputToken` back
/// to the vault. The vault verifies the exact balance delta received.
interface IYieldStrategy {
    function indexPool() external view returns (address);
    function outputToken() external view returns (address);
    function vault() external view returns (address);

    function executeHarvest(uint256 yieldShares, bytes calldata strategyData)
        external
        returns (uint256 outputAmount);
}
