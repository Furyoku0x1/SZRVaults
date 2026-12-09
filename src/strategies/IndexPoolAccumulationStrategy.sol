// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IPriceOracle } from "../interfaces/IPriceOracle.sol";
import { ISwapAdapter } from "../interfaces/ISwapAdapter.sol";
import { BaseAccumulationStrategy } from "./BaseAccumulationStrategy.sol";

/// @notice Synchronous EVM yield-accumulation strategy.
/// @dev Exits harvested `IndexPool` shares into underlying tokens, swaps non-target tokens into
/// `targetToken` (directly on `indexPool`, via a second `targetPool`, or via an external
/// `ISwapAdapter` such as Uniswap V3, hookless Uniswap V4, or 0x RFQ), enforces `IPriceOracle`
/// slippage bounds, and delivers `targetToken` to the bound `IndexYieldVault` for streaming.
contract IndexPoolAccumulationStrategy is BaseAccumulationStrategy {
    using SafeTransferLib for address;

    address public immutable targetToken;
    /// Token inside `indexPool` used as intermediate asset for 2-hop pool or external swaps.
    address public immutable bridgeToken;
    /// Optional second `IndexPool` containing `(bridgeToken, targetToken)`.
    address public immutable targetPool;
    /// Optional external `ISwapAdapter` (Uniswap V3, hookless V4, or RouterSwapAdapter).
    ISwapAdapter public immutable swapAdapter;

    error InvalidRoute();

    event YieldAccumulated(uint256 yieldShares, uint256 convertedUsd, uint256 targetOut);

    constructor(
        address indexPool_,
        IPriceOracle oracle_,
        uint16 maxSlippageBps_,
        address targetToken_,
        address bridgeToken_,
        address targetPool_,
        ISwapAdapter swapAdapter_
    ) BaseAccumulationStrategy(indexPool_, oracle_, maxSlippageBps_) {
        if (targetToken_ == address(0)) revert ZeroAddress();
        bool hasPool = targetPool_ != address(0);
        bool hasAdapter = address(swapAdapter_) != address(0);
        if (hasPool) {
            if (hasAdapter) revert InvalidRoute();
        }
        bool twoHop = hasPool ? true : hasAdapter;
        if (twoHop) {
            if (bridgeToken_ == address(0)) revert InvalidRoute();
            if (bridgeToken_ == targetToken_) revert InvalidRoute();
        }
        targetToken = targetToken_;
        bridgeToken = twoHop ? bridgeToken_ : targetToken_;
        targetPool = targetPool_;
        swapAdapter = swapAdapter_;
    }

    function outputToken() external view returns (address) {
        return targetToken;
    }

    /// @notice Converts `yieldShares` into `targetToken`, bounded by `IPriceOracle` prices.
    /// @param strategyData When `swapAdapter == 0`: optional `abi.encode(uint256 minTargetOut)`.
    /// When `swapAdapter != 0`: `abi.encode(uint256 minTargetOut, bytes externalSwapData)`.
    function executeHarvest(uint256 yieldShares, bytes calldata strategyData)
        external
        nonReentrant
        onlyVault
        returns (uint256 outputAmount)
    {
        if (yieldShares == 0) revert ZeroAmount();
        (uint256 keeperMinOut, bytes memory externalSwapData) =
            _decodeStrategyData(strategyData);

        (address[] memory tokens, uint256[] memory received) = _exitIndexPool(yieldShares);
        (uint256 intermediateOut, uint256 swappedOut, uint256 convertedUsd) =
            _swapBasketOnPool(indexPool, tokens, received, bridgeToken);
        if (intermediateOut == 0) revert NothingConverted();

        if (address(swapAdapter) != address(0)) {
            convertedUsd += oracle.valueUsd(bridgeToken, intermediateOut - swappedOut);
            uint256 minOut = _minOutputFromUsd(convertedUsd, targetToken);
            outputAmount = _swapViaAdapter(
                swapAdapter, bridgeToken, targetToken, intermediateOut, minOut, externalSwapData
            );
        } else if (targetPool != address(0)) {
            convertedUsd += oracle.valueUsd(bridgeToken, intermediateOut - swappedOut);
            outputAmount = _swapExactIn(targetPool, bridgeToken, targetToken, intermediateOut);
            _enforceOracleFloor(convertedUsd, targetToken, outputAmount);
        } else {
            outputAmount = intermediateOut;
            _enforceSwapFloor(convertedUsd, targetToken, swappedOut);
        }
        if (outputAmount == 0) revert NothingConverted();
        if (outputAmount < keeperMinOut) revert OracleSlippage(outputAmount, keeperMinOut);

        targetToken.safeTransfer(vault, outputAmount);
        emit YieldAccumulated(yieldShares, convertedUsd, outputAmount);
    }

    function _decodeStrategyData(bytes calldata strategyData)
        internal
        view
        returns (uint256 keeperMinOut, bytes memory externalSwapData)
    {
        if (strategyData.length == 0) return (0, "");
        if (address(swapAdapter) != address(0)) {
            return abi.decode(strategyData, (uint256, bytes));
        }
        keeperMinOut = abi.decode(strategyData, (uint256));
    }
}
