// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IIndexPoolFactory } from "../interfaces/IIndexPoolFactory.sol";
import { IYieldStrategy } from "../interfaces/IYieldStrategy.sol";
import { IndexYieldVault } from "./IndexYieldVault.sol";

/// @notice Permissionless factory for deploying `IndexYieldVault` instances over verified SZR
/// `IndexPool`s.
contract IndexYieldVaultFactory {
    IIndexPoolFactory public immutable indexPoolFactory;

    mapping(address vault => bool) public isVault;
    address[] internal allVaults;
    mapping(address pool => address[]) internal vaultsByPool;

    error ZeroAddress();
    error UnknownIndexPool();

    event VaultCreated(
        address indexed vault,
        address indexed indexPool,
        address indexed strategy,
        address outputToken,
        address curator
    );

    constructor(IIndexPoolFactory indexPoolFactory_) {
        if (address(indexPoolFactory_) == address(0)) revert ZeroAddress();
        indexPoolFactory = indexPoolFactory_;
    }

    function createVault(IndexYieldVault.Config calldata cfg) external returns (address vault) {
        if (!indexPoolFactory.isPool(cfg.indexPool)) revert UnknownIndexPool();
        vault = address(new IndexYieldVault(cfg));
        isVault[vault] = true;
        allVaults.push(vault);
        vaultsByPool[cfg.indexPool].push(vault);
        emit VaultCreated(
            vault,
            cfg.indexPool,
            cfg.strategy,
            IndexYieldVault(vault).outputToken(),
            cfg.curator
        );
    }

    function vaultCount() external view returns (uint256) {
        return allVaults.length;
    }

    function vaultAt(uint256 index) external view returns (address) {
        return allVaults[index];
    }

    function vaultsForPool(address indexPool) external view returns (address[] memory) {
        return vaultsByPool[indexPool];
    }
}
