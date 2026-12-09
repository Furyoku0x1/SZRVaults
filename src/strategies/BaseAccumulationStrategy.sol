// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IIndexPool } from "../interfaces/IIndexPool.sol";
import { IPriceOracle } from "../interfaces/IPriceOracle.sol";
import { ISwapAdapter } from "../interfaces/ISwapAdapter.sol";
import { IYieldStrategy } from "../interfaces/IYieldStrategy.sol";

interface IStrategyToken {
    function decimals() external view returns (uint8);
}

/// @notice Shared base for oracle-bounded yield-accumulation strategies over an SZR `IndexPool`.
/// @dev Exits harvested `IndexPool` shares into underlying tokens, values converted tokens through
/// any chain-agnostic `IPriceOracle` (Chainlink, ERC-4626 share rates, or Elysium read
/// precompiles), and enforces `maxSlippageBps` so permissionless keepers cannot sandwich harvests.
abstract contract BaseAccumulationStrategy is IYieldStrategy, ReentrancyGuard {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    uint16 public constant MAX_SLIPPAGE_BPS = 2_000;

    address public immutable indexPool;
    IPriceOracle public immutable oracle;
    uint16 public immutable maxSlippageBps;
    address public immutable deployer;

    address public vault;
    /// Harvest dust per token whose swap the pool refused, retried on the next harvest.
    mapping(address token => uint256) public carried;

    error ZeroAddress();
    error InvalidSlippage();
    error AlreadyBound();
    error NotDeployer();
    error NotVault();
    error ZeroAmount();
    error OracleSlippage(uint256 actual, uint256 minimum);
    error NothingConverted();
    error SwapRefused(address token);

    /// Largest refused swap leg, in 1e18 USD, that is carried forward instead of reverting.
    uint256 internal constant MAX_CARRIED_USD = 1e18;

    event VaultBound(address indexed vault);

    constructor(address indexPool_, IPriceOracle oracle_, uint16 maxSlippageBps_) {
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

    /// @dev Converts this harvest's exited tokens into `quoteToken` via `pool`. Only the amounts
    /// in `received` (plus dust carried from earlier harvests) are touched, so balances the
    /// strategy holds for other purposes never enter the swap or the slippage check.
    /// @return quoteTotal Quote received from the exit plus all swap proceeds.
    /// @return swappedOut Swap proceeds only.
    /// @return swappedUsd Oracle USD value of the tokens that were swapped.
    function _swapBasketOnPool(
        address pool,
        address[] memory tokens,
        uint256[] memory received,
        address quoteToken
    ) internal returns (uint256 quoteTotal, uint256 swappedOut, uint256 swappedUsd) {
        uint256 count = tokens.length;
        for (uint256 index; index < count; index++) {
            address token = tokens[index];
            if (token == quoteToken) {
                quoteTotal += received[index];
                continue;
            }
            uint256 amount = received[index] + carried[token];
            if (amount == 0) continue;
            (bool swapped, uint256 outAmount) = _trySwapExactIn(pool, token, quoteToken, amount);
            if (!swapped) {
                // Only dust may wait for a later harvest. A real amount the pool refuses
                // (swap or outflow limit hit) would pile up and never clear, so the harvest
                // fails and the keeper retries with fewer shares.
                if (oracle.valueUsd(token, amount) >= MAX_CARRIED_USD) {
                    revert SwapRefused(token);
                }
                carried[token] = amount;
                continue;
            }
            carried[token] = 0;
            swappedOut += outAmount;
            swappedUsd += oracle.valueUsd(token, amount);
        }
        quoteTotal += swappedOut;
    }

    /// @dev Oracle floor for a direct conversion: applies to the swapped legs only, so the
    /// unswapped quote leg cannot loosen it.
    function _enforceSwapFloor(uint256 swappedUsd, address quoteToken, uint256 swappedOut)
        internal
        view
    {
        if (swappedUsd == 0) return;
        _enforceOracleFloor(swappedUsd, quoteToken, swappedOut);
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

    /// @dev Executes an external swap via `ISwapAdapter` (Uniswap V3, hookless Uniswap V4, or
    /// allowlisted aggregator), resetting approvals and checking the exact `tokenOut` delta.
    function _swapViaAdapter(
        ISwapAdapter adapter,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minOut,
        bytes memory swapData
    ) internal returns (uint256 amountOut) {
        uint256 beforeOut = tokenOut.balanceOf(address(this));
        tokenIn.safeApproveWithRetry(address(adapter), amountIn);
        adapter.swap(tokenIn, tokenOut, amountIn, minOut, address(this), swapData);
        tokenIn.safeApprove(address(adapter), 0);
        uint256 afterOut = tokenOut.balanceOf(address(this));
        if (afterOut > beforeOut) amountOut = afterOut - beforeOut;
        if (amountOut < minOut) revert OracleSlippage(amountOut, minOut);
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
        return _minOutputFromUsd(usdWad, targetToken, maxSlippageBps);
    }

    /// @dev Raw `targetToken` units worth `usdWad` at the oracle price, less `slippageBps`.
    function _minOutputFromUsd(uint256 usdWad, address targetToken, uint256 slippageBps)
        internal
        view
        returns (uint256)
    {
        uint256 targetPx = oracle.priceUsd(targetToken);
        uint8 decimals = IStrategyToken(targetToken).decimals();
        uint256 expected = usdWad.fullMulDiv(10 ** decimals, targetPx);
        return expected * (10_000 - slippageBps) / 10_000;
    }
}
