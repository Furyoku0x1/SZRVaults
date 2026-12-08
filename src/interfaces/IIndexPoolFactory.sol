// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Minimal interface for `IndexPoolFactory` from `~/SZR/src/index/IndexPoolFactory.sol`.
interface IIndexPoolFactory {
    function isPool(address pool) external view returns (bool);
}
