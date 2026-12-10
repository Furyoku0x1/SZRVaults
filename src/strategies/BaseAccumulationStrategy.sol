// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IIndexPools, IIndexShare } from "../interfaces/IIndexPools.sol";
import { IPriceOracle } from "../interfaces/IPriceOracle.sol";
import { ISwapAdapter } from "../interfaces/ISwapAdapter.sol";
import { IYieldStrategy } from "../interfaces/IYieldStrategy.sol";

interface IStrategyToken {
    function decimals() external view returns (uint8);
}

/// @notice Shared base for oracle-bounded yield-accumulation strategies over an SZR `IndexPools`
/// pool share.
/// @dev Pulls the fee tokens the vault approved for a harvest, values converted tokens through
/// any chain-agnostic `IPriceOracle` (Chainlink, ERC-4626 share rates, or Elysium read
/// precompiles), and enforces `maxSlippageBps` so permissionless keepers cannot sandwich harvests.
abstract contract BaseAccumulationStrategy is IYieldStrategy, ReentrancyGuard {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    uint16 public constant MAX_SLIPPAGE_BPS = 2_000;

    /// The pool's share token; the pool itself lives in the `pools` singleton under `poolId`.
    address public immutable indexPool;
    IIndexPools public immutable pools;
    uint256 public immutable poolId;
    IPriceOracle public immutable oracle;
    uint16 public immutable maxSlippageBps;
    address public immutable deployer;

    address public vault;
    /// Harvest dust per token whose swap the pool refused, retried on the next harvest.
    mapping(address token => uint256) public carried;
    /// External swap route fixed at construction, so permissionless callers never choose it.
    bytes public swapRoute;

    error ZeroAddress();
    error InvalidSlippage();
    error AlreadyBound();
    error NotDeployer();
    error NotVault();
    error ZeroAmount();
    error OracleSlippage(uint256 actual, uint256 minimum);
    error NothingConverted();
    error SwapRefused(address token);
    error UnspentInput(uint256 unspent);
    error NotRouteCurator();
    error RouteIsFixed();
    error UnknownPool();
    error LengthMismatch();

    /// Largest refused swap leg, in 1e18 USD, that is carried forward instead of reverting.
    uint256 internal constant MAX_CARRIED_USD = 1e18;

    event VaultBound(address indexed vault);

    constructor(address indexPool_, IPriceOracle oracle_, uint16 maxSlippageBps_) {
        if (indexPool_ == address(0)) revert ZeroAddress();
        if (address(oracle_) == address(0)) revert ZeroAddress();
        if (maxSlippageBps_ > MAX_SLIPPAGE_BPS) revert InvalidSlippage();
        IIndexPools pools_ = IIndexPools(IIndexShare(indexPool_).pools());
        if (address(pools_) == address(0)) revert ZeroAddress();
        uint256 poolId_ = pools_.idOf(indexPool_);
        if (poolId_ == 0) revert UnknownPool();
        indexPool = indexPool_;
        pools = pools_;
        poolId = poolId_;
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

    /// @dev Pool id of `share` on `pools`: 0 for `address(0)` (an optional pool left unset),
    /// otherwise it must be a share of the same singleton, since every swap goes through it.
    function _poolId(address share) internal view returns (uint256 id) {
        if (share == address(0)) return 0;
        id = pools.idOf(share);
        if (id == 0) revert UnknownPool();
    }

    /// @dev Pulls each non-zero `amounts[i]` of `tokens[i]` that the vault approved for this
    /// harvest and returns the exact amounts received.
    function _pullFees(address[] calldata tokens, uint256[] calldata amounts)
        internal
        returns (address[] memory pulled, uint256[] memory received)
    {
        uint256 count = tokens.length;
        if (amounts.length != count) revert LengthMismatch();
        pulled = tokens;
        received = new uint256[](count);
        for (uint256 index; index < count; index++) {
            uint256 amount = amounts[index];
            if (amount == 0) continue;
            address token = tokens[index];
            uint256 before = token.balanceOf(address(this));
            token.safeTransferFrom(vault, address(this), amount);
            uint256 afterBal = token.balanceOf(address(this));
            if (afterBal > before) received[index] = afterBal - before;
        }
    }

    /// @dev Converts this harvest's pulled tokens into `quoteToken` on pool `id`. Only the amounts
    /// in `received` (plus dust carried from earlier harvests) are touched, so balances the
    /// strategy holds for other purposes never enter the swap or the slippage check.
    /// @return quoteTotal Quote pulled as fees plus all swap proceeds.
    /// @return swappedOut Swap proceeds only.
    /// @return swappedUsd Oracle USD value of the tokens that were swapped.
    function _swapBasketOnPool(
        uint256 id,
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
            (bool swapped, uint256 outAmount) = _trySwapExactIn(id, token, quoteToken, amount);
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

    /// @dev Swaps `amountIn` of `tokenIn` for `tokenOut` on pool `id`, clearing approval
    /// immediately afterward. Returns `(false, 0)` only when `quoteSwap` refuses (e.g. dust).
    function _trySwapExactIn(uint256 id, address tokenIn, address tokenOut, uint256 amountIn)
        internal
        returns (bool swapped, uint256 amountOut)
    {
        try pools.quoteSwap(id, tokenIn, tokenOut, amountIn, true) returns (
            uint256, uint256 quoted
        ) {
            if (quoted == 0) return (false, 0);
        } catch {
            return (false, 0);
        }
        return (true, _swapExactIn(id, tokenIn, tokenOut, amountIn));
    }

    /// @dev Unconditional one-step exact-in swap on pool `id` (reverts if it cannot execute).
    /// No pool minimum: every caller holds the result to an oracle floor.
    function _swapExactIn(uint256 id, address tokenIn, address tokenOut, uint256 amountIn)
        internal
        returns (uint256 amountOut)
    {
        IIndexPools.Step[] memory steps = new IIndexPools.Step[](1);
        steps[0] = IIndexPools.Step({
            id: id,
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            amount: amountIn,
            exactIn: true,
            limit: 0
        });
        tokenIn.safeApproveWithRetry(address(pools), amountIn);
        (, uint256[] memory amountsOut) = pools.swap(steps, address(this), block.timestamp);
        tokenIn.safeApprove(address(pools), 0);
        amountOut = amountsOut[0];
    }

    /// @dev Stores `route` after the adapter confirms it is a fixed, executable path.
    function _initSwapRoute(
        ISwapAdapter adapter,
        address tokenIn,
        address tokenOut,
        bytes memory route
    ) internal {
        if (address(adapter) == address(0)) revert ZeroAddress();
        adapter.checkRoute(tokenIn, tokenOut, route);
        swapRoute = route;
    }

    /// @dev Caller-supplied `swapData` is only for adapters that cannot have a fixed route
    /// (per-swap aggregator calldata), and only from `curator`. With a fixed route nobody
    /// overrides it: a route of the caller's choosing can keep the whole slippage allowance.
    function _checkSwapData(bytes memory swapData, address curator_) internal view {
        if (swapData.length == 0) return;
        if (msg.sender != curator_) revert NotRouteCurator();
        if (swapRoute.length != 0) revert RouteIsFixed();
    }

    /// @dev Executes an external swap via `ISwapAdapter` (Uniswap V3, hookless Uniswap V4, or
    /// allowlisted aggregator), resetting approvals and checking the exact `tokenOut` delta.
    /// Reverts if any `tokenIn` comes back unspent: nothing downstream would reuse it.
    function _swapViaAdapter(
        ISwapAdapter adapter,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minOut,
        bytes memory swapData
    ) internal returns (uint256 amountOut) {
        uint256 beforeOut = tokenOut.balanceOf(address(this));
        uint256 beforeIn = tokenIn.balanceOf(address(this));
        tokenIn.safeApproveWithRetry(address(adapter), amountIn);
        adapter.swap(tokenIn, tokenOut, amountIn, minOut, address(this), swapData);
        tokenIn.safeApprove(address(adapter), 0);
        uint256 unspent = tokenIn.balanceOf(address(this)) + amountIn - beforeIn;
        if (unspent != 0) revert UnspentInput(unspent);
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
