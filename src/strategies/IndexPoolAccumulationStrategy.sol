// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IHyperCoreOracle } from "../interfaces/IHyperCoreOracle.sol";
import { BaseAccumulationStrategy } from "./BaseAccumulationStrategy.sol";

/// @notice Synchronous EVM yield-accumulation strategy.
/// @dev Exits harvested `IndexPool` shares into underlying tokens, swaps non-target tokens into
/// `targetToken` (either directly on `indexPool`, or through `bridgeToken` + `targetPool`),
/// enforces HyperCore read-precompile oracle slippage bounds, and delivers `targetToken` to the
/// bound `IndexYieldVault` for immediate pro-rata streaming.
contract IndexPoolAccumulationStrategy is BaseAccumulationStrategy {
    using SafeTransferLib for address;

    address public immutable targetToken;
    /// Token inside `indexPool` used as intermediate asset when `targetPool != address(0)`.
    address public immutable bridgeToken;
    /// Optional second `IndexPool` containing `(bridgeToken, targetToken)`. Zero means direct.
    address public immutable targetPool;

    error InvalidRoute();

    event YieldAccumulated(uint256 yieldShares, uint256 convertedUsd, uint256 targetOut);

    constructor(
        address indexPool_,
        IHyperCoreOracle oracle_,
        uint16 maxSlippageBps_,
        address targetToken_,
        address bridgeToken_,
        address targetPool_
    ) BaseAccumulationStrategy(indexPool_, oracle_, maxSlippageBps_) {
        if (targetToken_ == address(0)) revert ZeroAddress();
        if (targetPool_ != address(0)) {
            if (bridgeToken_ == address(0)) revert InvalidRoute();
            if (bridgeToken_ == targetToken_) revert InvalidRoute();
        }
        targetToken = targetToken_;
        bridgeToken = targetPool_ == address(0) ? targetToken_ : bridgeToken_;
        targetPool = targetPool_;
    }

    function outputToken() external view returns (address) {
        return targetToken;
    }

    /// @notice Converts `yieldShares` into `targetToken`, bounded by HyperCore oracle prices.
    /// @param strategyData Optional ABI-encoded `uint256 minTargetOut` supplied by the keeper.
    function executeHarvest(uint256 yieldShares, bytes calldata strategyData)
        external
        nonReentrant
        onlyVault
        returns (uint256 outputAmount)
    {
        if (yieldShares == 0) revert ZeroAmount();
        uint256 keeperMinOut;
        if (strategyData.length != 0) keeperMinOut = abi.decode(strategyData, (uint256));

        (address[] memory tokens, uint256[] memory received) = _exitIndexPool(yieldShares);
        (uint256 intermediateOut, uint256 swappedOut, uint256 convertedUsd) =
            _swapBasketOnPool(indexPool, tokens, received, bridgeToken);
        if (intermediateOut == 0) revert NothingConverted();

        if (targetPool == address(0)) {
            outputAmount = intermediateOut;
            _enforceSwapFloor(convertedUsd, targetToken, swappedOut);
        } else {
            // Everything goes through the second hop, so the floor covers the whole basket.
            convertedUsd += oracle.valueUsd(bridgeToken, intermediateOut - swappedOut);
            outputAmount = _swapExactIn(targetPool, bridgeToken, targetToken, intermediateOut);
            _enforceOracleFloor(convertedUsd, targetToken, outputAmount);
        }
        if (outputAmount == 0) revert NothingConverted();
        if (outputAmount < keeperMinOut) revert OracleSlippage(outputAmount, keeperMinOut);

        targetToken.safeTransfer(vault, outputAmount);
        emit YieldAccumulated(yieldShares, convertedUsd, outputAmount);
    }
}
