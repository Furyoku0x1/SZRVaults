// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Pluggable yield-accumulation strategy bound to a single `IndexYieldVault`.
/// @dev The vault approves `amounts[i]` of each fee token `tokens[i]` (the pool's tokens, with
/// zero for `outputToken`) and then calls `executeHarvest`. The strategy pulls what it uses
/// inside the call, converts it into `outputToken` (or a receipt ERC20 representing an
/// asynchronous position) and transfers `outputToken` back to the vault. The vault clears the
/// approvals afterwards and verifies the exact balance delta received.
interface IYieldStrategy {
    function indexPool() external view returns (address);
    function outputToken() external view returns (address);
    function vault() external view returns (address);

    function executeHarvest(
        address[] calldata tokens,
        uint256[] calldata amounts,
        bytes calldata strategyData
    ) external returns (uint256 outputAmount);
}
