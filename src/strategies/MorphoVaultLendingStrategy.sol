// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IHyperCoreOracle } from "../interfaces/IHyperCoreOracle.sol";
import { IMorphoVault } from "../interfaces/IMorpho.sol";
import { ERC8021Lib } from "../lending/ERC8021Lib.sol";
import { BaseAccumulationStrategy } from "./BaseAccumulationStrategy.sol";

/// @notice Yield-on-yield accumulation strategy for Morpho Vault V2 / MetaMorpho, Borro Markets
/// (`bUSDG`, `bSPY`, `bNVDA`, `steakUSDG`), and Longbow Finance (`lbcoreUSDG`, `lbfrontUSDG`,
/// `lbETH`) lending vaults, with optional ERC-8021 Longbow Builders calldata attribution.
/// @dev Exits harvested `IndexPool` shares, swaps into `lendingAsset` under oracle slippage
/// bounds, deposits into `lendingVault` with `receiver = vault`, and streams the interest-bearing
/// ERC-4626 shares to `IndexYieldVault` depositors so harvested yield keeps compounding interest.
contract MorphoVaultLendingStrategy is BaseAccumulationStrategy {
    using SafeTransferLib for address;

    IMorphoVault public immutable lendingVault;
    address public immutable lendingAsset;
    address public immutable bridgeToken;
    address public immutable targetPool;
    bytes private _builderSuffix;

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
        address targetPool_,
        string memory builderCode_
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
        _builderSuffix = ERC8021Lib.encodeSuffix(builderCode_);
    }

    /// @notice Returns the interest-bearing Morpho/Borro/Longbow ERC-4626 share token.
    function outputToken() external view returns (address) {
        return address(lendingVault);
    }

    /// @notice Returns the ERC-8021 builder attribution suffix appended to vault deposits (empty
    /// when attribution is disabled).
    function builderSuffix() external view returns (bytes memory) {
        return _builderSuffix;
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

        (address[] memory tokens, uint256[] memory received) = _exitIndexPool(yieldShares);
        (uint256 intermediateOut, uint256 swappedOut, uint256 convertedUsd) =
            _swapBasketOnPool(indexPool, tokens, received, bridgeToken);
        if (intermediateOut == 0) revert NothingConverted();

        uint256 assetOut;
        if (targetPool == address(0)) {
            assetOut = intermediateOut;
            _enforceSwapFloor(convertedUsd, lendingAsset, swappedOut);
        } else {
            // Everything goes through the second hop, so the floor covers the whole basket.
            convertedUsd += oracle.valueUsd(bridgeToken, intermediateOut - swappedOut);
            assetOut = _swapExactIn(targetPool, bridgeToken, lendingAsset, intermediateOut);
            _enforceOracleFloor(convertedUsd, lendingAsset, assetOut);
        }

        lendingAsset.safeApproveWithRetry(address(lendingVault), assetOut);
        vaultSharesOut =
            ERC8021Lib.depositVault(address(lendingVault), assetOut, vault, _builderSuffix);
        lendingAsset.safeApprove(address(lendingVault), 0);

        if (vaultSharesOut == 0) revert NothingConverted();
        if (vaultSharesOut < keeperMinShares) {
            revert OracleSlippage(vaultSharesOut, keeperMinShares);
        }
        emit YieldLent(yieldShares, convertedUsd, assetOut, vaultSharesOut);
    }
}
