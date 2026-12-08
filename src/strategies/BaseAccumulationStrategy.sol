// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IHyperCoreOracle } from "../interfaces/IHyperCoreOracle.sol";
import { IIndexPool } from "../interfaces/IIndexPool.sol";
import { IYieldStrategy } from "../interfaces/IYieldStrategy.sol";

interface IStrategyToken {
    function decimals() external view returns (uint8);
}

/// @notice Shared base for oracle-bounded yield-accumulation strategies over an SZR `IndexPool`.
/// @dev Exits harvested `IndexPool` shares into underlying tokens, values converted tokens through
/// an Elysium / HyperCore read-precompile oracle, and enforces `maxSlippageBps` so permissionless
/// keepers cannot sandwich harvests.
abstract contract BaseAccumulationStrategy is IYieldStrategy, ReentrancyGuard {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    uint16 public constant MAX_SLIPPAGE_BPS = 2_000;

    address public immutable indexPool;
    IHyperCoreOracle public immutable oracle;
    uint16 public immutable maxSlippageBps;
    address public immutable deployer;

    address public vault;

    error ZeroAddress();
    error InvalidSlippage();
    error AlreadyBound();
    error NotDeployer();
    error NotVault();
    error ZeroAmount();
    error OracleSlippage(uint256 actual, uint256 minimum);
    error NothingConverted();

    event VaultBound(address indexed vault);

    constructor(address indexPool_, IHyperCoreOracle oracle_, uint16 maxSlippageBps_) {
        if (indexPool_ == address(0)) revert ZeroAddress();
        if (address(oracle_) == address(0)) revert ZeroAddress();
        if (maxSlippageBps_ > MAX_SLIPPAGE_BPS) revert InvalidSlippage();
        indexPool = indexPool_;
        oracle = oracle_;
        maxSlippageBps = maxSlippageBps_;
        deployer = msg.sender;
    }

    modifier onlyVault() {
        if (msg.sender != vault) revert NotVault();
        _;
    }

    /// @notice One-time binding to the `IndexYieldVault` that owns this strategy.
    function bindVault(address vault_) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (vault != address(0)) revert AlreadyBound();
        if (vault_ == address(0)) revert ZeroAddress();
        vault = vault_;
        emit VaultBound(vault_);
    }

    /// @dev Exits `yieldShares` from `indexPool` and returns exact received token amounts.
    function _exitIndexPool(uint256 yieldShares)
        internal
        returns (address[] memory tokens, uint256[] memory received)
    {
        IIndexPool pool = IIndexPool(indexPool);
        tokens = pool.tokens();
        uint256 count = tokens.length;
        uint256[] memory before = new uint256[](count);
        for (uint256 index; index < count; index++) {
            before[index] = tokens[index].balanceOf(address(this));
        }
        uint256[] memory minOut = new uint256[](count);
        address[] memory deferring = new address[](0);
        pool.exit(yieldShares, minOut, deferring, block.timestamp);

        received = new uint256[](count);
        for (uint256 index; index < count; index++) {
            uint256 afterBal = tokens[index].balanceOf(address(this));
            if (afterBal > before[index]) received[index] = afterBal - before[index];
        }
    }

    /// @dev Converts all pool tokens into `quoteToken` via `indexPool`, skipping only dust below
    /// the pool's minimum trade size (which remains in the strategy for subsequent harvests).
    function _swapBasketOnPool(address pool, address[] memory tokens, address quoteToken)
        internal
        returns (uint256 quoteReceived, uint256 convertedUsd)
    {
        uint256 initialQuote = quoteToken.balanceOf(address(this));
        if (initialQuote != 0) {
            quoteReceived = initialQuote;
            convertedUsd = oracle.valueUsd(quoteToken, initialQuote);
        }
        uint256 count = tokens.length;
        for (uint256 index; index < count; index++) {
            address token = tokens[index];
            if (token == quoteToken) continue;
            uint256 amount = token.balanceOf(address(this));
            if (amount == 0) continue;
            (bool swapped, uint256 outAmount) = _trySwapExactIn(pool, token, quoteToken, amount);
            if (!swapped) continue;
            quoteReceived += outAmount;
            convertedUsd += oracle.valueUsd(token, amount);
        }
    }

    /// @dev Swaps `amountIn` of `tokenIn` for `tokenOut` on an `IndexPool`, clearing approval
    /// immediately afterward. Returns `(false, 0)` only when `quoteSwap` refuses (e.g. dust).
    function _trySwapExactIn(address pool, address tokenIn, address tokenOut, uint256 amountIn)
        internal
        returns (bool swapped, uint256 amountOut)
    {
        try IIndexPool(pool).quoteSwap(tokenIn, tokenOut, amountIn, true) returns (
            uint256, uint256 quoted
        ) {
            if (quoted == 0) return (false, 0);
        } catch {
            return (false, 0);
        }
        tokenIn.safeApproveWithRetry(pool, amountIn);
        (, amountOut) = IIndexPool(pool)
            .swap(tokenIn, tokenOut, amountIn, true, 0, address(this), block.timestamp);
        tokenIn.safeApprove(pool, 0);
        return (true, amountOut);
    }

    /// @dev Unconditional swap on an `IndexPool` (reverts if the swap cannot execute).
    function _swapExactIn(address pool, address tokenIn, address tokenOut, uint256 amountIn)
        internal
        returns (uint256 amountOut)
    {
        tokenIn.safeApproveWithRetry(pool, amountIn);
        (, amountOut) = IIndexPool(pool)
            .swap(tokenIn, tokenOut, amountIn, true, 0, address(this), block.timestamp);
        tokenIn.safeApprove(pool, 0);
    }

    /// @dev Verifies `actualOut` meets the HyperCore oracle minimum for `convertedUsd`.
    function _enforceOracleFloor(uint256 convertedUsd, address targetToken, uint256 actualOut)
        internal
        view
    {
        if (convertedUsd == 0) revert NothingConverted();
        uint256 minimum = _minOutputFromUsd(convertedUsd, targetToken);
        if (actualOut < minimum) revert OracleSlippage(actualOut, minimum);
    }

    function _minOutputFromUsd(uint256 usdWad, address targetToken)
        internal
        view
        returns (uint256)
    {
        uint256 targetPx = oracle.priceUsd(targetToken);
        uint8 decimals = IStrategyToken(targetToken).decimals();
        uint256 expected = usdWad.fullMulDiv(10 ** decimals, targetPx);
        return expected * (10_000 - maxSlippageBps) / 10_000;
    }
}
