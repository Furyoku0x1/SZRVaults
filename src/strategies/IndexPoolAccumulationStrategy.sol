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
    /// `IndexPools` id of `targetPool` (0 when unset).
    uint256 public immutable targetPoolId;
    /// Optional external `ISwapAdapter` (Uniswap V3, hookless V4, or RouterSwapAdapter).
    ISwapAdapter public immutable swapAdapter;

    error InvalidRoute();

    event YieldAccumulated(uint256 convertedUsd, uint256 targetOut);

    constructor(
        address indexPool_,
        IPriceOracle oracle_,
        uint16 maxSlippageBps_,
        address targetToken_,
        address bridgeToken_,
        address targetPool_,
        ISwapAdapter swapAdapter_,
        bytes memory swapRoute_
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
        targetPoolId = _poolId(targetPool_);
        swapAdapter = swapAdapter_;
        if (hasAdapter) {
            _initSwapRoute(swapAdapter_, bridgeToken_, targetToken_, swapRoute_);
        } else if (swapRoute_.length != 0) {
            revert InvalidRoute();
        }
    }

    function outputToken() external view returns (address) {
        return targetToken;
    }

    /// @notice Converts the harvest's fee tokens into `targetToken`, bounded by
    /// `IPriceOracle` prices.
    /// @param strategyData Optional `abi.encode(uint256 minTargetOut)`. The external route is the
    /// immutable `swapRoute`; `harvest` is permissionless, so the caller never supplies one.
    function executeHarvest(
        address[] calldata tokensIn,
        uint256[] calldata amounts,
        bytes calldata strategyData
    ) external nonReentrant onlyVault returns (uint256 outputAmount) {
        uint256 keeperMinOut =
            strategyData.length == 0 ? 0 : abi.decode(strategyData, (uint256));

        (address[] memory tokens, uint256[] memory received) = _pullFees(tokensIn, amounts);
        (uint256 intermediateOut, uint256 swappedOut, uint256 convertedUsd) =
            _swapBasketOnPool(poolId, tokens, received, bridgeToken);
        if (intermediateOut == 0) revert NothingConverted();

        if (address(swapAdapter) != address(0)) {
            convertedUsd += oracle.valueUsd(bridgeToken, intermediateOut - swappedOut);
            uint256 minOut = _minOutputFromUsd(convertedUsd, targetToken);
            outputAmount = _swapViaAdapter(
                swapAdapter, bridgeToken, targetToken, intermediateOut, minOut, swapRoute
            );
        } else if (targetPool != address(0)) {
            convertedUsd += oracle.valueUsd(bridgeToken, intermediateOut - swappedOut);
            outputAmount = _swapExactIn(targetPoolId, bridgeToken, targetToken, intermediateOut);
            _enforceOracleFloor(convertedUsd, targetToken, outputAmount);
        } else {
            outputAmount = intermediateOut;
            _enforceSwapFloor(convertedUsd, targetToken, swappedOut);
        }
        if (outputAmount == 0) revert NothingConverted();
        if (outputAmount < keeperMinOut) revert OracleSlippage(outputAmount, keeperMinOut);

        targetToken.safeTransfer(vault, outputAmount);
        emit YieldAccumulated(convertedUsd, outputAmount);
    }
}
