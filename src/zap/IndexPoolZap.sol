// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IIndexPool } from "../interfaces/IIndexPool.sol";
import { IIndexPoolFactory } from "../interfaces/IIndexPoolFactory.sol";
import { IIndexYieldVault } from "../interfaces/IIndexYieldVault.sol";
import { ISwapAdapter } from "../interfaces/ISwapAdapter.sol";

interface IZapWrappedNative {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

interface IZapVaultFactory {
    function isVault(address vault) external view returns (bool);
}

/// @notice Stateless single-token zap for entering and exiting SZR `IndexPool`s and
/// `IndexYieldVault`s from any pool ERC-20 or the native gas token (`HYPE` / `ETH`).
/// @dev Spec: `docs/specs/index-pool-zap.md`. Holds no tokens or native gas between calls, has
/// no owner, clears all approvals after use, and refunds any leftover join dust to `msg.sender`.
contract IndexPoolZap is ReentrancyGuard {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    struct SwapZapParams {
        address target;
        ISwapAdapter adapter;
        address tokenIn;
        address poolToken;
        uint256 amountIn;
        uint256 minPoolTokenOut;
        bytes adapterData;
        uint256[] swapAmounts;
        uint256 minOut;
        address receiver;
        uint256 deadline;
    }

    IIndexPoolFactory public immutable indexPoolFactory;
    IZapVaultFactory public immutable vaultFactory;
    address public immutable wrappedNative;

    error ZeroAddress();
    error ZeroAmount();
    error Expired();
    error UnknownPool();
    error UnknownVault();
    error TokenNotInPool();
    error InvalidValue();
    error UnexpectedValue();
    error InvalidSwapAmounts();
    error TransferMismatch();
    error Slippage();
    error NotWrappedNative();

    event ZappedJoin(
        address indexed sender,
        address indexed pool,
        address indexed receiver,
        address tokenIn,
        uint256 amountIn,
        uint256 sharesOut
    );
    event ZappedDepositVault(
        address indexed sender,
        address indexed vault,
        address indexed receiver,
        address tokenIn,
        uint256 amountIn,
        uint256 indexShares,
        uint256 vaultShares
    );
    event ZappedExit(
        address indexed sender,
        address indexed pool,
        address indexed receiver,
        uint256 sharesIn,
        address tokenOut,
        uint256 amountOut
    );
    event ZappedRedeemVault(
        address indexed sender,
        address indexed vault,
        address indexed receiver,
        uint256 vaultSharesIn,
        uint256 indexShares,
        address tokenOut,
        uint256 amountOut
    );

    constructor(
        IIndexPoolFactory indexPoolFactory_,
        IZapVaultFactory vaultFactory_,
        address wrappedNative_
    ) {
        if (address(indexPoolFactory_) == address(0)) {
            revert ZeroAddress();
        }
        if (wrappedNative_ == address(0)) revert ZeroAddress();
        indexPoolFactory = indexPoolFactory_;
        vaultFactory = vaultFactory_;
        wrappedNative = wrappedNative_;
    }

    /// @notice Accepts native gas only from `wrappedNative` during unwrapping.
    receive() external payable {
        if (msg.sender != wrappedNative) revert NotWrappedNative();
    }

    /// @notice Single-token zap directly into an SZR `IndexPool`.
    /// @param tokenIn Pool ERC-20 address, or `address(0)` for native gas (`HYPE` / `ETH`).
    /// @param swapAmounts Optional per-token input allocations to swap from `tokenIn` into each
    /// other pool token. Pass an empty array to auto-allocate by pool weights.
    function zapJoin(
        address pool,
        address tokenIn,
        uint256 amountIn,
        uint256[] calldata swapAmounts,
        uint256 minSharesOut,
        address receiver,
        uint256 deadline
    ) external payable nonReentrant returns (uint256 sharesOut) {
        _checkCommon(receiver, amountIn, deadline);
        if (!indexPoolFactory.isPool(pool)) revert UnknownPool();
        sharesOut = _joinFromSingleToken(pool, tokenIn, amountIn, swapAmounts, deadline);
        if (sharesOut < minSharesOut) revert Slippage();
        pool.safeTransfer(receiver, sharesOut);
        emit ZappedJoin(msg.sender, pool, receiver, tokenIn, amountIn, sharesOut);
    }

    /// @notice Single-token zap into an SZR `IndexPool` followed immediately by depositing the
    /// minted index shares into `vault`.
    function zapDepositVault(
        address vault,
        address tokenIn,
        uint256 amountIn,
        uint256[] calldata swapAmounts,
        uint256 minVaultSharesOut,
        address receiver,
        uint256 deadline
    ) external payable nonReentrant returns (uint256 indexShares, uint256 vaultShares) {
        _checkCommon(receiver, amountIn, deadline);
        address pool = _verifiedVaultPool(vault);
        indexShares = _joinFromSingleToken(pool, tokenIn, amountIn, swapAmounts, deadline);

        pool.safeApproveWithRetry(vault, indexShares);
        vaultShares = IIndexYieldVault(vault).deposit(indexShares, receiver);
        pool.safeApprove(vault, 0);
        if (vaultShares < minVaultSharesOut) revert Slippage();

        emit ZappedDepositVault(
            msg.sender, vault, receiver, tokenIn, amountIn, indexShares, vaultShares
        );
    }

    /// @notice Swaps an arbitrary external `tokenIn` (or native gas) into `poolToken` via an
    /// `ISwapAdapter` (Uniswap V3, hookless Uniswap V4, or aggregator), then zaps into an
    /// `IndexPool` in one transaction.
    function zapSwapAndJoin(SwapZapParams calldata p)
        external
        payable
        nonReentrant
        returns (uint256 sharesOut)
    {
        _checkCommon(p.receiver, p.amountIn, p.deadline);
        if (!indexPoolFactory.isPool(p.target)) revert UnknownPool();
        uint256 poolTokAmt = _swapInputViaAdapter(p);
        sharesOut = _joinFromHeldToken(
            p.target, p.poolToken, p.poolToken, poolTokAmt, p.swapAmounts, p.deadline
        );
        if (sharesOut < p.minOut) revert Slippage();
        p.target.safeTransfer(p.receiver, sharesOut);
        emit ZappedJoin(msg.sender, p.target, p.receiver, p.tokenIn, p.amountIn, sharesOut);
    }

    /// @notice Swaps an arbitrary external `tokenIn` (or native gas) into `poolToken` via an
    /// `ISwapAdapter`, zaps into the vault's `IndexPool`, and deposits into `IndexYieldVault`
    /// in one transaction.
    function zapSwapAndDepositVault(SwapZapParams calldata p)
        external
        payable
        nonReentrant
        returns (uint256 indexShares, uint256 vaultShares)
    {
        _checkCommon(p.receiver, p.amountIn, p.deadline);
        address pool = _verifiedVaultPool(p.target);
        uint256 poolTokAmt = _swapInputViaAdapter(p);
        indexShares = _joinFromHeldToken(
            pool, p.poolToken, p.poolToken, poolTokAmt, p.swapAmounts, p.deadline
        );

        pool.safeApproveWithRetry(p.target, indexShares);
        vaultShares = IIndexYieldVault(p.target).deposit(indexShares, p.receiver);
        pool.safeApprove(p.target, 0);
        if (vaultShares < p.minOut) revert Slippage();

        emit ZappedDepositVault(
            msg.sender, p.target, p.receiver, p.tokenIn, p.amountIn, indexShares, vaultShares
        );
    }

    /// @notice Single-token exit from an SZR `IndexPool` into `tokenOut` (or `address(0)` for
    /// native gas).
    function zapExit(
        address pool,
        uint256 shares,
        address tokenOut,
        uint256 minAmountOut,
        address receiver,
        uint256 deadline
    ) external nonReentrant returns (uint256 amountOut) {
        _checkCommon(receiver, shares, deadline);
        if (!indexPoolFactory.isPool(pool)) revert UnknownPool();
        _pullExact(pool, shares);
        amountOut = _exitToSingleToken(pool, shares, tokenOut, receiver, deadline);
        if (amountOut < minAmountOut) revert Slippage();
        emit ZappedExit(msg.sender, pool, receiver, shares, tokenOut, amountOut);
    }

    /// @notice Redeems `vaultShares` from `vault` (preserving `msg.sender`'s accrued rewards) and
    /// exits the underlying `IndexPool` into a single `tokenOut` (or `address(0)` for native gas).
    function zapRedeemVault(
        address vault,
        uint256 vaultShares,
        address tokenOut,
        uint256 minAmountOut,
        address receiver,
        uint256 deadline
    ) external nonReentrant returns (uint256 indexShares, uint256 amountOut) {
        _checkCommon(receiver, vaultShares, deadline);
        address pool = _verifiedVaultPool(vault);
        // Redeeming directly from `msg.sender` settles accrued vault rewards onto `msg.sender`.
        indexShares = IIndexYieldVault(vault).redeem(vaultShares, address(this), msg.sender);
        amountOut = _exitToSingleToken(pool, indexShares, tokenOut, receiver, deadline);
        if (amountOut < minAmountOut) revert Slippage();
        emit ZappedRedeemVault(
            msg.sender, vault, receiver, vaultShares, indexShares, tokenOut, amountOut
        );
    }

    /// @notice View estimate of `zapExit` output at current pool balances.
    function quoteZapExit(address pool, uint256 shares, address tokenOut)
        external
        view
        returns (uint256 amountOut)
    {
        if (!indexPoolFactory.isPool(pool)) revert UnknownPool();
        if (shares == 0) return 0;
        address resolvedOut = _resolve(tokenOut);
        address[] memory tokens = IIndexPool(pool).tokens();
        uint256 targetIdx = _findToken(tokens, resolvedOut);
        uint256[] memory exited = IIndexPool(pool).previewExit(shares);
        amountOut = exited[targetIdx];
        for (uint256 index; index < tokens.length; index++) {
            if (index == targetIdx) continue;
            if (exited[index] == 0) continue;
            try IIndexPool(pool)
                .quoteSwap(tokens[index], resolvedOut, exited[index], true) returns (
                uint256, uint256 quoted
            ) {
                amountOut += quoted;
            } catch { }
        }
    }

    function _swapInputViaAdapter(SwapZapParams calldata p) internal returns (uint256 outAmt) {
        if (address(p.adapter) == address(0)) revert ZeroAddress();
        if (p.poolToken == address(0)) revert ZeroAddress();
        address resolvedIn = _resolve(p.tokenIn);
        _takeInput(p.tokenIn, p.amountIn);

        uint256 beforeOut = p.poolToken.balanceOf(address(this));
        resolvedIn.safeApproveWithRetry(address(p.adapter), p.amountIn);
        p.adapter
            .swap(
                resolvedIn,
                p.poolToken,
                p.amountIn,
                p.minPoolTokenOut,
                address(this),
                p.adapterData
            );
        resolvedIn.safeApprove(address(p.adapter), 0);
        uint256 afterOut = p.poolToken.balanceOf(address(this));
        if (afterOut > beforeOut) outAmt = afterOut - beforeOut;
        if (outAmt < p.minPoolTokenOut) revert Slippage();
    }

    function _joinFromSingleToken(
        address pool,
        address tokenIn,
        uint256 amountIn,
        uint256[] calldata swapAmounts,
        uint256 deadline
    ) internal returns (uint256 shares) {
        address resolvedIn = _resolve(tokenIn);
        address[] memory tokens = IIndexPool(pool).tokens();
        uint256 inIdx = _findToken(tokens, resolvedIn);
        uint256[] memory swaps =
            _resolveSwapAmounts(pool, tokens.length, inIdx, amountIn, swapAmounts);
        _takeInput(tokenIn, amountIn);
        shares = _joinFromAllocated(pool, tokens, inIdx, tokenIn, amountIn, swaps, deadline);
    }

    function _joinFromHeldToken(
        address pool,
        address resolvedIn,
        address refundToken,
        uint256 amountIn,
        uint256[] calldata swapAmounts,
        uint256 deadline
    ) internal returns (uint256 shares) {
        address[] memory tokens = IIndexPool(pool).tokens();
        uint256 inIdx = _findToken(tokens, resolvedIn);
        uint256[] memory swaps =
            _resolveSwapAmounts(pool, tokens.length, inIdx, amountIn, swapAmounts);
        shares = _joinFromAllocated(pool, tokens, inIdx, refundToken, amountIn, swaps, deadline);
    }

    function _joinFromAllocated(
        address pool,
        address[] memory tokens,
        uint256 inIdx,
        address refundToken,
        uint256 amountIn,
        uint256[] memory swaps,
        uint256 deadline
    ) internal returns (uint256 shares) {
        uint256[] memory held = _swapForJoin(pool, tokens, inIdx, amountIn, swaps, deadline);

        shares = _maxJoinShares(pool, held);
        if (shares == 0) revert Slippage();

        uint256[] memory needed = IIndexPool(pool).previewJoin(shares);
        for (uint256 index; index < tokens.length; index++) {
            if (needed[index] != 0) tokens[index].safeApproveWithRetry(pool, needed[index]);
        }
        IIndexPool(pool).join(shares, needed, deadline);
        for (uint256 index; index < tokens.length; index++) {
            if (needed[index] != 0) tokens[index].safeApprove(pool, 0);
            uint256 dust = held[index] - needed[index];
            if (dust == 0) continue;
            if (index == inIdx) {
                _sendOrUnwrap(refundToken, msg.sender, dust);
            } else {
                tokens[index].safeTransfer(msg.sender, dust);
            }
        }
    }

    function _resolveSwapAmounts(
        address pool,
        uint256 count,
        uint256 inIdx,
        uint256 amountIn,
        uint256[] calldata custom
    ) internal view returns (uint256[] memory swaps) {
        swaps = new uint256[](count);
        if (custom.length == 0) {
            uint256[] memory weights = IIndexPool(pool).weights();
            for (uint256 index; index < count; index++) {
                if (index == inIdx) continue;
                swaps[index] = amountIn.mulWad(weights[index]);
            }
            return swaps;
        }
        if (custom.length != count) revert InvalidSwapAmounts();
        if (custom[inIdx] != 0) revert InvalidSwapAmounts();
        uint256 total;
        for (uint256 index; index < count; index++) {
            swaps[index] = custom[index];
            total += custom[index];
        }
        if (total >= amountIn) revert InvalidSwapAmounts();
    }

    function _swapForJoin(
        address pool,
        address[] memory tokens,
        uint256 inIdx,
        uint256 amountIn,
        uint256[] memory swaps,
        uint256 deadline
    ) internal returns (uint256[] memory held) {
        held = new uint256[](tokens.length);
        address resolvedIn = tokens[inIdx];
        uint256 spent;
        for (uint256 index; index < tokens.length; index++) {
            if (index == inIdx) continue;
            uint256 swapIn = swaps[index];
            if (swapIn == 0) continue;
            resolvedIn.safeApproveWithRetry(pool, swapIn);
            (uint256 used, uint256 received) = IIndexPool(pool)
                .swap(resolvedIn, tokens[index], swapIn, true, 0, address(this), deadline);
            resolvedIn.safeApprove(pool, 0);
            spent += used;
            held[index] = received;
        }
        held[inIdx] = amountIn - spent;
    }

    function _maxJoinShares(address pool, uint256[] memory held)
        internal
        view
        returns (uint256)
    {
        uint256[] memory bals = IIndexPool(pool).balances();
        uint256 supply = IIndexPool(pool).totalSupply();
        uint256 best = type(uint256).max;
        for (uint256 index; index < held.length; index++) {
            if (bals[index] == 0) return 0;
            uint256 cap = held[index].fullMulDiv(supply, bals[index]);
            if (cap < best) best = cap;
        }
        return best == type(uint256).max ? 0 : best;
    }

    function _exitToSingleToken(
        address pool,
        uint256 shares,
        address tokenOut,
        address receiver,
        uint256 deadline
    ) internal returns (uint256 totalOut) {
        address resolvedOut = _resolve(tokenOut);
        address[] memory tokens = IIndexPool(pool).tokens();
        uint256 outIdx = _findToken(tokens, resolvedOut);
        uint256[] memory exited = _exitExact(pool, tokens, shares, deadline);

        totalOut = exited[outIdx];
        for (uint256 index; index < tokens.length; index++) {
            if (index == outIdx) continue;
            uint256 amt = exited[index];
            if (amt == 0) continue;
            (bool ok, uint256 got) =
                _trySwapToTarget(pool, tokens[index], resolvedOut, amt, deadline);
            if (ok) {
                totalOut += got;
            } else {
                // Forward dust below `MIN_TRADE` directly so the exit never reverts or strands.
                tokens[index].safeTransfer(receiver, amt);
            }
        }
        if (totalOut != 0) _sendOrUnwrap(tokenOut, receiver, totalOut);
    }

    function _exitExact(address pool, address[] memory tokens, uint256 shares, uint256 deadline)
        internal
        returns (uint256[] memory exited)
    {
        uint256 count = tokens.length;
        uint256[] memory before = new uint256[](count);
        for (uint256 index; index < count; index++) {
            before[index] = tokens[index].balanceOf(address(this));
        }
        uint256[] memory minOut = new uint256[](count);
        address[] memory deferring = new address[](0);
        IIndexPool(pool).exit(shares, minOut, deferring, deadline);

        exited = new uint256[](count);
        for (uint256 index; index < count; index++) {
            uint256 afterBal = tokens[index].balanceOf(address(this));
            if (afterBal > before[index]) exited[index] = afterBal - before[index];
        }
    }

    function _trySwapToTarget(
        address pool,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 deadline
    ) internal returns (bool ok, uint256 amountOut) {
        try IIndexPool(pool).quoteSwap(tokenIn, tokenOut, amountIn, true) returns (
            uint256, uint256 quoted
        ) {
            if (quoted == 0) return (false, 0);
        } catch {
            return (false, 0);
        }
        tokenIn.safeApproveWithRetry(pool, amountIn);
        (, amountOut) = IIndexPool(pool)
            .swap(tokenIn, tokenOut, amountIn, true, 0, address(this), deadline);
        tokenIn.safeApprove(pool, 0);
        return (true, amountOut);
    }

    function _verifiedVaultPool(address vault) internal view returns (address pool) {
        if (address(vaultFactory) != address(0)) {
            if (!vaultFactory.isVault(vault)) revert UnknownVault();
        }
        pool = IIndexYieldVault(vault).indexPool();
        if (!indexPoolFactory.isPool(pool)) revert UnknownPool();
    }

    function _checkCommon(address receiver, uint256 amount, uint256 deadline) internal view {
        if (block.timestamp > deadline) revert Expired();
        if (receiver == address(0)) revert ZeroAddress();
        if (receiver == address(this)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
    }

    function _takeInput(address tokenIn, uint256 amountIn) internal {
        if (tokenIn == address(0)) {
            if (msg.value != amountIn) revert InvalidValue();
            IZapWrappedNative(wrappedNative).deposit{ value: amountIn }();
            return;
        }
        if (msg.value != 0) revert UnexpectedValue();
        _pullExact(tokenIn, amountIn);
    }

    function _pullExact(address token, uint256 amount) internal {
        uint256 before = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        if (token.balanceOf(address(this)) != before + amount) revert TransferMismatch();
    }

    function _sendOrUnwrap(address rawToken, address to, uint256 amount) internal {
        if (rawToken == address(0)) {
            IZapWrappedNative(wrappedNative).withdraw(amount);
            SafeTransferLib.safeTransferETH(to, amount);
            return;
        }
        rawToken.safeTransfer(to, amount);
    }

    function _resolve(address token) internal view returns (address) {
        return token == address(0) ? wrappedNative : token;
    }

    function _findToken(address[] memory tokens, address target)
        internal
        pure
        returns (uint256)
    {
        for (uint256 index; index < tokens.length; index++) {
            if (tokens[index] == target) return index;
        }
        revert TokenNotInPool();
    }
}
