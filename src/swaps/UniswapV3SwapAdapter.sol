// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { ISwapAdapter } from "../interfaces/ISwapAdapter.sol";

interface IUniswapV3Factory {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address);
}

interface IUniswapV3Pool {
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
}

/// @notice Stateless, ownerless Uniswap V3 `ISwapAdapter` supporting 1-hop and multi-hop exact-in
/// swaps on any EVM chain via factory-verified direct pool calls (`uniswapV3SwapCallback`).
/// @dev `swapData` is `abi.encode(uint24[] fees, address[] intermediates)` where
/// `fees.length == intermediates.length + 1`. Works identically across canonical Uniswap V3 and
/// V3 forks on Robinhood Chain, Arbitrum, Base, Optimism, Mainnet, and Elysium without depending
/// on SwapRouter01 vs SwapRouter02 ABI differences.
contract UniswapV3SwapAdapter is ISwapAdapter {
    using SafeTransferLib for address;

    uint160 internal constant MIN_SQRT_RATIO_PLUS_ONE = 4_295_128_740;
    uint160 internal constant MAX_SQRT_RATIO_MINUS_ONE =
        1_461_446_703_485_210_103_287_273_052_203_988_822_378_723_970_341;
    uint256 internal constant MAX_HOPS = 4;

    IUniswapV3Factory public immutable factory;

    uint256 private _locked;

    error ZeroAddress();
    error ZeroAmount();
    error SameToken();
    error InvalidPath();
    error PoolNotFound();
    error UnauthorizedCallback();
    error AmountOverflow();
    error InsufficientOutput(uint256 actual, uint256 minimum);
    error Reentrancy();
    error PartialFill();

    constructor(IUniswapV3Factory factory_) {
        if (address(factory_) == address(0)) revert ZeroAddress();
        factory = factory_;
        _locked = 1;
    }

    /// @inheritdoc ISwapAdapter
    function swap(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient,
        bytes calldata swapData
    ) external returns (uint256 amountOut) {
        if (_locked != 1) revert Reentrancy();
        _locked = 2;

        if (tokenIn == address(0)) revert ZeroAddress();
        if (tokenOut == address(0)) revert ZeroAddress();
        if (recipient == address(0)) revert ZeroAddress();
        if (tokenIn == tokenOut) revert SameToken();
        if (amountIn == 0) revert ZeroAmount();

        (uint24[] memory fees, address[] memory intermediates) =
            abi.decode(swapData, (uint24[], address[]));
        uint256 hops = fees.length;
        if (hops == 0) revert InvalidPath();
        if (hops > MAX_HOPS) revert InvalidPath();
        if (intermediates.length + 1 != hops) revert InvalidPath();

        tokenIn.safeTransferFrom(msg.sender, address(this), amountIn);

        uint256 currentIn = amountIn;
        address hopIn = tokenIn;
        for (uint256 i; i < hops; i++) {
            address hopOut = i + 1 == hops ? tokenOut : intermediates[i];
            address hopRecipient = i + 1 == hops ? recipient : address(this);
            currentIn = _executeHop(hopIn, hopOut, fees[i], currentIn, hopRecipient);
            hopIn = hopOut;
        }

        amountOut = currentIn;
        if (amountOut < minAmountOut) revert InsufficientOutput(amountOut, minAmountOut);
        _locked = 1;
    }

    /// @inheritdoc ISwapAdapter
    function checkRoute(address tokenIn, address tokenOut, bytes calldata swapData)
        external
        view
    {
        (uint24[] memory fees, address[] memory intermediates) =
            abi.decode(swapData, (uint24[], address[]));
        uint256 hops = fees.length;
        if (hops == 0) revert InvalidPath();
        if (hops > MAX_HOPS) revert InvalidPath();
        if (intermediates.length + 1 != hops) revert InvalidPath();
        address hopIn = tokenIn;
        for (uint256 i; i < hops; i++) {
            address hopOut = i + 1 == hops ? tokenOut : intermediates[i];
            if (hopIn == hopOut) revert InvalidPath();
            if (factory.getPool(hopIn, hopOut, fees[i]) == address(0)) revert PoolNotFound();
            hopIn = hopOut;
        }
    }

    /// @notice Canonical Uniswap V3 swap callback, verified against `factory.getPool`.
    function uniswapV3SwapCallback(
        int256 amount0Delta,
        int256 amount1Delta,
        bytes calldata data
    ) external {
        if (_locked != 2) revert UnauthorizedCallback();
        (address hopIn, address hopOut, uint24 fee) =
            abi.decode(data, (address, address, uint24));
        address expectedPool = factory.getPool(hopIn, hopOut, fee);
        if (expectedPool == address(0)) revert UnauthorizedCallback();
        if (msg.sender != expectedPool) revert UnauthorizedCallback();

        uint256 owed;
        if (amount0Delta > 0) {
            owed = uint256(amount0Delta);
        } else if (amount1Delta > 0) {
            owed = uint256(amount1Delta);
        }
        if (owed == 0) revert ZeroAmount();
        hopIn.safeTransfer(msg.sender, owed);
    }

    function _executeHop(
        address hopIn,
        address hopOut,
        uint24 fee,
        uint256 amountIn,
        address hopRecipient
    ) internal returns (uint256 hopOutAmt) {
        if (hopOut == address(0)) revert ZeroAddress();
        if (hopIn == hopOut) revert InvalidPath();
        if (amountIn > uint256(type(int256).max)) revert AmountOverflow();

        address pool = factory.getPool(hopIn, hopOut, fee);
        if (pool == address(0)) revert PoolNotFound();

        bool zeroForOne = hopIn < hopOut;
        (int256 amount0, int256 amount1) = IUniswapV3Pool(pool)
            .swap(
                hopRecipient,
                zeroForOne,
                int256(amountIn),
                zeroForOne ? MIN_SQRT_RATIO_PLUS_ONE : MAX_SQRT_RATIO_MINUS_ONE,
                abi.encode(hopIn, hopOut, fee)
            );
        // The price limit is the range end, so a short fill means the pool ran out of
        // liquidity. Revert instead of stranding the unspent input in this adapter.
        if ((zeroForOne ? amount0 : amount1) != int256(amountIn)) revert PartialFill();
        int256 outDelta = zeroForOne ? -amount1 : -amount0;
        if (outDelta <= 0) revert ZeroAmount();
        hopOutAmt = uint256(outDelta);
    }
}
