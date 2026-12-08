// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice HyperCore write predeploy (`0x3333333333333333333333333333333333333333` on HyperEVM
/// and compatible Elysium CoreWriter deployments).
interface ICoreWriter {
    function sendRawAction(bytes calldata data) external;
}
