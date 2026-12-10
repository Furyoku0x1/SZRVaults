// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IMorphoVault } from "../interfaces/IMorpho.sol";
import { IPriceOracle } from "../interfaces/IPriceOracle.sol";
import { ISwapAdapter } from "../interfaces/ISwapAdapter.sol";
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
    /// `IndexPools` id of `targetPool` (0 when unset).
    uint256 public immutable targetPoolId;
    ISwapAdapter public immutable swapAdapter;
    bytes private _builderSuffix;

    error InvalidRoute();

    event YieldLent(uint256 convertedUsd, uint256 assetDeposited, uint256 vaultSharesOut);

    constructor(
        address indexPool_,
        IPriceOracle oracle_,
        uint16 maxSlippageBps_,
        IMorphoVault lendingVault_,
        address bridgeToken_,
        address targetPool_,
        ISwapAdapter swapAdapter_,
        bytes memory swapRoute_,
        string memory builderCode_
    ) BaseAccumulationStrategy(indexPool_, oracle_, maxSlippageBps_) {
        if (address(lendingVault_) == address(0)) revert ZeroAddress();
        address asset_ = lendingVault_.asset();
        if (asset_ == address(0)) revert ZeroAddress();
        bool hasPool = targetPool_ != address(0);
        bool hasAdapter = address(swapAdapter_) != address(0);
        if (hasPool) {
            if (hasAdapter) revert InvalidRoute();
        }
        bool twoHop = hasPool ? true : hasAdapter;
        if (twoHop) {
            if (bridgeToken_ == address(0)) revert InvalidRoute();
            if (bridgeToken_ == asset_) revert InvalidRoute();
        }
        lendingVault = lendingVault_;
        lendingAsset = asset_;
        bridgeToken = twoHop ? bridgeToken_ : asset_;
        targetPool = targetPool_;
        targetPoolId = _poolId(targetPool_);
        swapAdapter = swapAdapter_;
        if (hasAdapter) {
            _initSwapRoute(swapAdapter_, bridgeToken_, asset_, swapRoute_);
        } else if (swapRoute_.length != 0) {
            revert InvalidRoute();
        }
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

    /// @notice Converts the harvest's fee tokens into `lendingAsset`, enforces oracle
    /// slippage bounds, and deposits into `lendingVault` for `vault`.
    /// @param strategyData Optional `abi.encode(uint256 minVaultShares)`. The external route is
    /// the immutable `swapRoute`; `harvest` is permissionless, so the caller never supplies one.
    function executeHarvest(
        address[] calldata tokensIn,
        uint256[] calldata amounts,
        bytes calldata strategyData
    ) external nonReentrant onlyVault returns (uint256 vaultSharesOut) {
        uint256 keeperMinShares =
            strategyData.length == 0 ? 0 : abi.decode(strategyData, (uint256));

        (address[] memory tokens, uint256[] memory received) = _pullFees(tokensIn, amounts);
        (uint256 intermediateOut, uint256 swappedOut, uint256 convertedUsd) =
            _swapBasketOnPool(poolId, tokens, received, bridgeToken);
        if (intermediateOut == 0) revert NothingConverted();

        uint256 assetOut;
        if (address(swapAdapter) != address(0)) {
            convertedUsd += oracle.valueUsd(bridgeToken, intermediateOut - swappedOut);
            uint256 minOut = _minOutputFromUsd(convertedUsd, lendingAsset);
            assetOut = _swapViaAdapter(
                swapAdapter, bridgeToken, lendingAsset, intermediateOut, minOut, swapRoute
            );
        } else if (targetPool != address(0)) {
            convertedUsd += oracle.valueUsd(bridgeToken, intermediateOut - swappedOut);
            assetOut = _swapExactIn(targetPoolId, bridgeToken, lendingAsset, intermediateOut);
            _enforceOracleFloor(convertedUsd, lendingAsset, assetOut);
        } else {
            assetOut = intermediateOut;
            _enforceSwapFloor(convertedUsd, lendingAsset, swappedOut);
        }

        lendingAsset.safeApproveWithRetry(address(lendingVault), assetOut);
        vaultSharesOut =
            ERC8021Lib.depositVault(address(lendingVault), assetOut, vault, _builderSuffix);
        lendingAsset.safeApprove(address(lendingVault), 0);

        if (vaultSharesOut == 0) revert NothingConverted();
        if (vaultSharesOut < keeperMinShares) {
            revert OracleSlippage(vaultSharesOut, keeperMinShares);
        }
        emit YieldLent(convertedUsd, assetOut, vaultSharesOut);
    }
}
