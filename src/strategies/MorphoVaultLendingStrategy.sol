// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IHyperCoreOracle } from "../interfaces/IHyperCoreOracle.sol";
import { IMorphoVault } from "../interfaces/IMorpho.sol";
import { BaseAccumulationStrategy } from "./BaseAccumulationStrategy.sol";

/// @notice Yield-on-yield accumulation strategy for Morpho Vault V2 / MetaMorpho and Borro
/// Markets lending vaults (`bUSDG`, `bSPY`, `bNVDA`, `steakUSDG`, etc.).
/// @dev Exits harvested `IndexPool` shares, swaps into `lendingAsset` under oracle slippage
/// bounds, deposits into `lendingVault` with `receiver = vault`, and streams the interest-bearing
/// ERC-4626 shares to `IndexYieldVault` depositors so harvested yield keeps compounding interest.
contract MorphoVaultLendingStrategy is BaseAccumulationStrategy {
    using SafeTransferLib for address;

    IMorphoVault public immutable lendingVault;
    address public immutable lendingAsset;
    address public immutable bridgeToken;
    address public immutable targetPool;

    error InvalidRoute();

    event YieldLent(
        uint256 yieldShares,
        uint256 convertedUsd,
        uint256 assetDeposited,
        uint256 vaultSharesOut
    );

    constructor(
        address indexPool_,
        IHyperCoreOracle oracle_,
        uint16 maxSlippageBps_,
        IMorphoVault lendingVault_,
        address bridgeToken_,
        address targetPool_
    ) BaseAccumulationStrategy(indexPool_, oracle_, maxSlippageBps_) {
        if (address(lendingVault_) == address(0)) revert ZeroAddress();
        address asset_ = lendingVault_.asset();
        if (asset_ == address(0)) revert ZeroAddress();
        if (targetPool_ != address(0)) {
            if (bridgeToken_ == address(0)) revert InvalidRoute();
            if (bridgeToken_ == asset_) revert InvalidRoute();
        }
        lendingVault = lendingVault_;
        lendingAsset = asset_;
        bridgeToken = targetPool_ == address(0) ? asset_ : bridgeToken_;
        targetPool = targetPool_;
    }

    /// @notice Returns the interest-bearing Morpho/Borro ERC-4626 share token streamed to holders.
    function outputToken() external view returns (address) {
        return address(lendingVault);
    }

    /// @notice Converts `yieldShares` into `lendingAsset`, enforces oracle slippage bounds, and
    /// deposits into `lendingVault` for `vault`.
    /// @param strategyData Optional ABI-encoded `uint256 minVaultSharesOut` supplied by keeper.
    function executeHarvest(uint256 yieldShares, bytes calldata strategyData)
        external
        nonReentrant
        onlyVault
        returns (uint256 vaultSharesOut)
    {
        if (yieldShares == 0) revert ZeroAmount();
        uint256 keeperMinShares;
        if (strategyData.length != 0) keeperMinShares = abi.decode(strategyData, (uint256));

        (address[] memory tokens,) = _exitIndexPool(yieldShares);
        (uint256 intermediateOut, uint256 convertedUsd) =
            _swapBasketOnPool(indexPool, tokens, bridgeToken);

        uint256 assetOut;
        if (targetPool == address(0)) {
            assetOut = intermediateOut;
        } else {
            if (intermediateOut == 0) revert NothingConverted();
            assetOut = _swapExactIn(targetPool, bridgeToken, lendingAsset, intermediateOut);
        }

        _enforceOracleFloor(convertedUsd, lendingAsset, assetOut);

        lendingAsset.safeApproveWithRetry(address(lendingVault), assetOut);
        vaultSharesOut = lendingVault.deposit(assetOut, vault);
        lendingAsset.safeApprove(address(lendingVault), 0);

        if (vaultSharesOut < keeperMinShares) {
            revert OracleSlippage(vaultSharesOut, keeperMinShares);
        }
        emit YieldLent(yieldShares, convertedUsd, assetOut, vaultSharesOut);
    }
}
