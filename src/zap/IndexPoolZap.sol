// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IIndexPools } from "../interfaces/IIndexPools.sol";
import { IIndexYieldVault } from "../interfaces/IIndexYieldVault.sol";
import { ISwapAdapter } from "../interfaces/ISwapAdapter.sol";

interface IZapWrappedNative {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

interface IZapVaultFactory {
    function isVault(address vault) external view returns (bool);
}

/// @notice Stateless single-token zap for entering and exiting pools of the SZR `IndexPools`
/// singleton and `IndexYieldVault`s from any pool ERC-20 or the native gas token (`HYPE` / `ETH`).
/// @dev Spec: `docs/specs/index-pool-zap.md`, `docs/specs/index-pools-port.md` section 4. Pools
/// are named by their share address. Holds no tokens, native gas or uncollected pool fees
/// between calls, has no owner, clears all approvals after use, and refunds any leftover join
/// dust to `msg.sender`. Shares pulled for an exit bring their holder's uncollected fees with
/// them; the exit collects them in the same balance window and pays them out with the rest.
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

    IIndexPools public immutable pools;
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

    constructor(IIndexPools pools_, IZapVaultFactory vaultFactory_, address wrappedNative_) {
        if (address(pools_) == address(0)) revert ZeroAddress();
        if (wrappedNative_ == address(0)) revert ZeroAddress();
        pools = pools_;
        vaultFactory = vaultFactory_;
        wrappedNative = wrappedNative_;
    }

    /// @notice Accepts native gas only from `wrappedNative` during unwrapping.
    receive() external payable {
        if (msg.sender != wrappedNative) revert NotWrappedNative();
    }

    /// @notice Single-token zap directly into the pool whose share is `pool`.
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
        uint256 id = _idOf(pool);
        sharesOut = _joinFromSingleToken(id, tokenIn, amountIn, swapAmounts, deadline);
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
        (address pool, uint256 id) = _verifiedVaultPool(vault);
        indexShares = _joinFromSingleToken(id, tokenIn, amountIn, swapAmounts, deadline);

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
        uint256 id = _idOf(p.target);
        uint256 poolTokAmt = _swapInputViaAdapter(p);
        sharesOut = _joinFromHeldToken(
            id, p.poolToken, p.poolToken, poolTokAmt, p.swapAmounts, p.deadline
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
        (address pool, uint256 id) = _verifiedVaultPool(p.target);
        uint256 poolTokAmt = _swapInputViaAdapter(p);
        indexShares = _joinFromHeldToken(
            id, p.poolToken, p.poolToken, poolTokAmt, p.swapAmounts, p.deadline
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
        uint256 id = _idOf(pool);
        _pullExact(pool, shares);
        amountOut = _exitToSingleToken(id, shares, tokenOut, receiver, deadline);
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
        (, uint256 id) = _verifiedVaultPool(vault);
        // Redeeming directly from `msg.sender` settles accrued vault rewards onto `msg.sender`.
        indexShares = IIndexYieldVault(vault).redeem(vaultShares, address(this), msg.sender);
        amountOut = _exitToSingleToken(id, indexShares, tokenOut, receiver, deadline);
        if (amountOut < minAmountOut) revert Slippage();
        emit ZappedRedeemVault(
            msg.sender, vault, receiver, vaultShares, indexShares, tokenOut, amountOut
        );
    }

    /// @notice Upper estimate of `zapExit` output: prices every leg at the pre-exit balances
    /// and ignores each swap's effect on the next (and the exit's on the pool), so for a
    /// multi-token exit it overstates. It also ignores the shares' uncollected fees. Callers
    /// must apply their own tolerance to it before passing it as `minAmountOut`.
    function quoteZapExit(address pool, uint256 shares, address tokenOut)
        external
        view
        returns (uint256 amountOut)
    {
        uint256 id = _idOf(pool);
        if (shares == 0) return 0;
        address resolvedOut = _resolve(tokenOut);
        address[] memory tokens = pools.tokens(id);
        uint256 targetIdx = _findToken(tokens, resolvedOut);
        uint256[] memory exited = pools.previewExit(id, shares);
        amountOut = exited[targetIdx];
        for (uint256 index; index < tokens.length; index++) {
            if (index == targetIdx) continue;
            if (exited[index] == 0) continue;
            try pools.quoteSwap(id, tokens[index], resolvedOut, exited[index], true) returns (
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
        uint256 beforeIn = resolvedIn.balanceOf(address(this));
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
        // An adapter may hand back input it could not spend; return it to the caller.
        uint256 leftover = resolvedIn.balanceOf(address(this)) - beforeIn;
        if (leftover != 0) _sendOrUnwrap(p.tokenIn, msg.sender, leftover);
    }

    function _joinFromSingleToken(
        uint256 id,
        address tokenIn,
        uint256 amountIn,
        uint256[] calldata swapAmounts,
        uint256 deadline
    ) internal returns (uint256 shares) {
        address resolvedIn = _resolve(tokenIn);
        address[] memory tokens = pools.tokens(id);
        uint256 inIdx = _findToken(tokens, resolvedIn);
        uint256[] memory swaps =
            _resolveSwapAmounts(id, tokens.length, inIdx, amountIn, swapAmounts);
        _takeInput(tokenIn, amountIn);
        shares = _joinFromAllocated(id, tokens, inIdx, tokenIn, amountIn, swaps, deadline);
    }

    function _joinFromHeldToken(
        uint256 id,
        address resolvedIn,
        address refundToken,
        uint256 amountIn,
        uint256[] calldata swapAmounts,
        uint256 deadline
    ) internal returns (uint256 shares) {
        address[] memory tokens = pools.tokens(id);
        uint256 inIdx = _findToken(tokens, resolvedIn);
        uint256[] memory swaps =
            _resolveSwapAmounts(id, tokens.length, inIdx, amountIn, swapAmounts);
        shares = _joinFromAllocated(id, tokens, inIdx, refundToken, amountIn, swaps, deadline);
    }

    function _joinFromAllocated(
        uint256 id,
        address[] memory tokens,
        uint256 inIdx,
        address refundToken,
        uint256 amountIn,
        uint256[] memory swaps,
        uint256 deadline
    ) internal returns (uint256 shares) {
        uint256[] memory held = _swapForJoin(id, tokens, inIdx, amountIn, swaps, deadline);

        shares = _maxJoinShares(id, held);
        if (shares == 0) revert Slippage();

        // Freshly minted shares carry no fees: `join` settles the zap before it mints.
        uint256[] memory needed = pools.previewJoin(id, shares);
        for (uint256 index; index < tokens.length; index++) {
            if (needed[index] != 0) {
                tokens[index].safeApproveWithRetry(address(pools), needed[index]);
            }
        }
        pools.join(id, shares, needed, deadline);
        for (uint256 index; index < tokens.length; index++) {
            if (needed[index] != 0) tokens[index].safeApprove(address(pools), 0);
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
        uint256 id,
        uint256 count,
        uint256 inIdx,
        uint256 amountIn,
        uint256[] calldata custom
    ) internal view returns (uint256[] memory swaps) {
        swaps = new uint256[](count);
        if (custom.length == 0) {
            uint256[] memory weights = pools.weights(id);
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
        uint256 id,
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
            (uint256 used, uint256 received) =
                _swap(id, resolvedIn, tokens[index], swapIn, deadline);
            spent += used;
            held[index] = received;
        }
        held[inIdx] = amountIn - spent;
    }

    function _maxJoinShares(uint256 id, uint256[] memory held) internal view returns (uint256) {
        uint256[] memory bals = pools.balances(id);
        uint256 supply = pools.totalSupply(id);
        uint256 best = type(uint256).max;
        for (uint256 index; index < held.length; index++) {
            if (bals[index] == 0) return 0;
            uint256 cap = held[index].fullMulDiv(supply, bals[index]);
            if (cap < best) best = cap;
        }
        return best == type(uint256).max ? 0 : best;
    }

    /// @dev Exits, collects the shares' fees, and converts everything to `tokenOut`. The fee
    /// list is the pool's tokens (so `outIdx` indexes both) then, for a nested pool, the inner
    /// pools' extra tokens, which the pool cannot swap and so are forwarded raw.
    function _exitToSingleToken(
        uint256 id,
        uint256 shares,
        address tokenOut,
        address receiver,
        uint256 deadline
    ) internal returns (uint256 totalOut) {
        address resolvedOut = _resolve(tokenOut);
        address[] memory tokens = pools.tokens(id);
        uint256 outIdx = _findToken(tokens, resolvedOut);
        address[] memory fees = pools.feeTokens(id);
        uint256[] memory exited = _exitExact(id, tokens.length, fees, shares, deadline);

        totalOut = exited[outIdx];
        for (uint256 index; index < fees.length; index++) {
            if (index == outIdx) continue;
            uint256 amt = exited[index];
            if (amt == 0) continue;
            (bool ok, uint256 got) =
                _trySwapToTarget(id, fees[index], resolvedOut, amt, deadline);
            if (ok) {
                totalOut += got;
            } else {
                // Forward dust below `MIN_TRADE` (or a token the pool cannot swap) directly so
                // the exit never reverts or strands.
                fees[index].safeTransfer(receiver, amt);
            }
        }
        if (totalOut != 0) _sendOrUnwrap(tokenOut, receiver, totalOut);
    }

    /// @dev Exits `shares` and collects, strictly, every fee the zap's shares brought, inside one
    /// balance window over `fees`. Fees left on the zap would go to the next user's shares.
    function _exitExact(
        uint256 id,
        uint256 count,
        address[] memory fees,
        uint256 shares,
        uint256 deadline
    ) internal returns (uint256[] memory exited) {
        uint256 feeCount = fees.length;
        uint256[] memory before = new uint256[](feeCount);
        for (uint256 index; index < feeCount; index++) {
            before[index] = fees[index].balanceOf(address(this));
        }
        uint256[] memory minOut = new uint256[](count);
        address[] memory deferring = new address[](0);
        pools.exit(id, shares, minOut, deferring, deadline);
        pools.collect(id, fees);

        exited = new uint256[](feeCount);
        for (uint256 index; index < feeCount; index++) {
            uint256 afterBal = fees[index].balanceOf(address(this));
            if (afterBal > before[index]) exited[index] = afterBal - before[index];
        }
    }

    function _trySwapToTarget(
        uint256 id,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 deadline
    ) internal returns (bool ok, uint256 amountOut) {
        try pools.quoteSwap(id, tokenIn, tokenOut, amountIn, true) returns (
            uint256, uint256 quoted
        ) {
            if (quoted == 0) return (false, 0);
        } catch {
            return (false, 0);
        }
        (, amountOut) = _swap(id, tokenIn, tokenOut, amountIn, deadline);
        return (true, amountOut);
    }

    /// @dev One-step exact-in swap on pool `id`, approval cleared after. No pool minimum: the
    /// caller's `minSharesOut` / `minAmountOut` bounds the whole zap.
    function _swap(
        uint256 id,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 deadline
    ) internal returns (uint256 used, uint256 received) {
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
        (uint256[] memory amountsIn, uint256[] memory amountsOut) =
            pools.swap(steps, address(this), deadline);
        tokenIn.safeApprove(address(pools), 0);
        return (amountsIn[0], amountsOut[0]);
    }

    function _idOf(address pool) internal view returns (uint256 id) {
        id = pools.idOf(pool);
        if (id == 0) revert UnknownPool();
    }

    function _verifiedVaultPool(address vault)
        internal
        view
        returns (address pool, uint256 id)
    {
        if (address(vaultFactory) != address(0)) {
            if (!vaultFactory.isVault(vault)) {
                revert UnknownVault();
            }
        }
        pool = IIndexYieldVault(vault).indexPool();
        id = _idOf(pool);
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
