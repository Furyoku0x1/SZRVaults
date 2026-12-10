// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IIndexPools } from "../interfaces/IIndexPools.sol";
import { IndexYieldVault } from "./IndexYieldVault.sol";

/// @notice Permissionless factory for deploying `IndexYieldVault` instances over pool shares of
/// one verified SZR `IndexPools` singleton.
contract IndexYieldVaultFactory {
    IIndexPools public immutable pools;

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

    constructor(IIndexPools pools_) {
        if (address(pools_) == address(0)) revert ZeroAddress();
        pools = pools_;
    }

    function createVault(IndexYieldVault.Config calldata cfg) external returns (address vault) {
        // Checked on this factory's own singleton, so a fake share pointing at a fake
        // singleton is refused.
        if (pools.idOf(cfg.indexPool) == 0) revert UnknownIndexPool();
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
