// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { ISwapAdapter } from "../interfaces/ISwapAdapter.sol";

/// @notice Minimal canonical Uniswap V4 `IPoolManager` interface (hookless exact-input swaps).
interface IUniswapV4PoolManager {
    struct PoolKey {
        address currency0;
        address currency1;
        uint24 fee;
        int24 tickSpacing;
        address hooks;
    }

    struct SwapParams {
        bool zeroForOne;
        int256 amountSpecified;
        uint160 sqrtPriceLimitX96;
    }

    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData)
        external
        returns (int256 balanceDelta);
    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
    function take(address currency, address to, uint256 amount) external;
}

/// @notice Stateless, ownerless, **strictly hookless** Uniswap V4 `ISwapAdapter`.
/// @dev Executes 1-hop and multi-hop exact-input swaps inside a single `IPoolManager.unlock()`
/// flash-accounting session with `PoolKey.hooks = address(0)` hardcoded on every hop—eliminating
/// arbitrary external hook attack surface while capturing V4 singleton gas efficiency across any
/// EVM chain with Uniswap V4 deployed.
/// `swapData` is `abi.encode(uint24[] fees, int24[] tickSpacings, address[] intermediates)` where
/// `fees.length == tickSpacings.length == intermediates.length + 1`.
contract UniswapV4HooklessAdapter is ISwapAdapter {
    using SafeTransferLib for address;

    struct UnlockPayload {
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint256 minAmountOut;
        address recipient;
        uint24[] fees;
        int24[] tickSpacings;
        address[] intermediates;
    }

    uint160 internal constant MIN_SQRT_RATIO_PLUS_ONE = 4_295_128_740;
    uint160 internal constant MAX_SQRT_RATIO_MINUS_ONE =
        1_461_446_703_485_210_103_287_273_052_203_988_822_378_723_970_341;
    uint256 internal constant MAX_HOPS = 4;

    IUniswapV4PoolManager public immutable poolManager;

    uint256 private _locked;

    error ZeroAddress();
    error ZeroAmount();
    error SameToken();
    error InvalidPath();
    error InvalidTickSpacing();
    error NotPoolManager();
    error AmountOverflow();
    error InsufficientOutput(uint256 actual, uint256 minimum);
    error Reentrancy();

    constructor(IUniswapV4PoolManager poolManager_) {
        if (address(poolManager_) == address(0)) revert ZeroAddress();
        poolManager = poolManager_;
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

        (uint24[] memory fees, int24[] memory tickSpacings, address[] memory intermediates) =
            abi.decode(swapData, (uint24[], int24[], address[]));
        _validatePath(fees.length, tickSpacings.length, intermediates.length);

        tokenIn.safeTransferFrom(msg.sender, address(this), amountIn);

        bytes memory result = poolManager.unlock(
            abi.encode(
                UnlockPayload({
                    tokenIn: tokenIn,
                    tokenOut: tokenOut,
                    amountIn: amountIn,
                    minAmountOut: minAmountOut,
                    recipient: recipient,
                    fees: fees,
                    tickSpacings: tickSpacings,
                    intermediates: intermediates
                })
            )
        );
        amountOut = abi.decode(result, (uint256));
        _locked = 1;
    }

    /// @inheritdoc ISwapAdapter
    /// @dev Checks the path shape only; this minimal `IPoolManager` interface cannot read
    /// whether a pool is initialized, so deployers must still run one swap before going live.
    function checkRoute(address tokenIn, address tokenOut, bytes calldata swapData)
        external
        pure
    {
        (uint24[] memory fees, int24[] memory tickSpacings, address[] memory intermediates) =
            abi.decode(swapData, (uint24[], int24[], address[]));
        uint256 hops = fees.length;
        _validatePath(hops, tickSpacings.length, intermediates.length);
        address hopIn = tokenIn;
        for (uint256 i; i < hops; i++) {
            address hopOut = i + 1 == hops ? tokenOut : intermediates[i];
            if (hopOut == address(0)) revert ZeroAddress();
            if (hopIn == hopOut) revert InvalidPath();
            if (tickSpacings[i] <= 0) revert InvalidTickSpacing();
            hopIn = hopOut;
        }
    }

    /// @notice Canonical Uniswap V4 `IUnlockCallback` invoked by `poolManager.unlock`.
    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        if (_locked != 2) revert NotPoolManager();

        UnlockPayload memory p = abi.decode(raw, (UnlockPayload));
        uint256 hops = p.fees.length;
        uint256 currentIn = p.amountIn;
        address hopIn = p.tokenIn;

        for (uint256 i; i < hops; i++) {
            address hopOut = i + 1 == hops ? p.tokenOut : p.intermediates[i];
            currentIn = _swapHooklessHop(hopIn, hopOut, p.fees[i], p.tickSpacings[i], currentIn);
            hopIn = hopOut;
        }

        if (currentIn < p.minAmountOut) revert InsufficientOutput(currentIn, p.minAmountOut);

        // Settle initial `tokenIn` into PoolManager and take final `tokenOut` to `recipient`.
        poolManager.sync(p.tokenIn);
        p.tokenIn.safeTransfer(address(poolManager), p.amountIn);
        poolManager.settle();
        poolManager.take(p.tokenOut, p.recipient, currentIn);

        return abi.encode(currentIn);
    }

    function _swapHooklessHop(
        address hopIn,
        address hopOut,
        uint24 fee,
        int24 tickSpacing,
        uint256 amountIn
    ) internal returns (uint256 amountOut) {
        if (hopOut == address(0)) revert ZeroAddress();
        if (hopIn == hopOut) revert InvalidPath();
        if (tickSpacing <= 0) revert InvalidTickSpacing();
        if (amountIn > uint256(type(int256).max)) revert AmountOverflow();

        bool zeroForOne = hopIn < hopOut;
        IUniswapV4PoolManager.PoolKey memory key = IUniswapV4PoolManager.PoolKey({
            currency0: zeroForOne ? hopIn : hopOut,
            currency1: zeroForOne ? hopOut : hopIn,
            fee: fee,
            tickSpacing: tickSpacing,
            hooks: address(0)
        });
        IUniswapV4PoolManager.SwapParams memory params = IUniswapV4PoolManager.SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: -int256(amountIn),
            sqrtPriceLimitX96: zeroForOne ? MIN_SQRT_RATIO_PLUS_ONE : MAX_SQRT_RATIO_MINUS_ONE
        });

        int256 delta = poolManager.swap(key, params, "");
        int128 amt0 = int128(delta >> 128);
        int128 amt1 = int128(delta);
        int128 outSigned = zeroForOne ? amt1 : amt0;
        if (outSigned <= 0) revert ZeroAmount();
        amountOut = uint256(uint128(outSigned));
    }

    function _validatePath(uint256 feeLen, uint256 tsLen, uint256 midLen) internal pure {
        if (feeLen == 0) revert InvalidPath();
        if (feeLen > MAX_HOPS) revert InvalidPath();
        if (feeLen != tsLen) revert InvalidPath();
        if (midLen + 1 != feeLen) revert InvalidPath();
    }
}
