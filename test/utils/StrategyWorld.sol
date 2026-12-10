// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IIndexPools } from "../../src/interfaces/IIndexPools.sol";
import { MockERC20 } from "../mocks/MockERC20.sol";
import { PoolsWorld } from "./PoolsWorld.sol";

/// @notice Extended `PoolsWorld` harness for strategy tests that use `MockERC20` tokens with
/// custom decimals, weights, and oracle-aligned pool reserves.
abstract contract StrategyWorld is PoolsWorld {
    /// @dev Creates and starts a real `IndexPools` pool from arbitrary `MockERC20` tokens,
    /// sorting `(tokens_, weights_, amounts_)` in ascending address order as the singleton needs.
    function _createCustomPool(
        address[] memory tokens_,
        uint256[] memory weights_,
        uint256[] memory amounts_,
        uint256 shares_,
        uint256 fee_
    ) internal returns (uint256 id, ERC20 share) {
        uint256 count = tokens_.length;
        address[] memory sortedTokens = new address[](count);
        uint256[] memory sortedWeights = new uint256[](count);
        uint256[] memory sortedAmounts = new uint256[](count);
        for (uint256 i; i < count; i++) {
            uint256 at = i;
            while (at > 0) {
                if (sortedTokens[at - 1] < tokens_[i]) break;
                sortedTokens[at] = sortedTokens[at - 1];
                sortedWeights[at] = sortedWeights[at - 1];
                sortedAmounts[at] = sortedAmounts[at - 1];
                at--;
            }
            sortedTokens[at] = tokens_[i];
            sortedWeights[at] = weights_[i];
            sortedAmounts[at] = amounts_[i];
        }
        for (uint256 i; i < count; i++) {
            MockERC20(sortedTokens[i]).mint(address(this), sortedAmounts[i]);
            MockERC20(sortedTokens[i]).approve(address(pools), FAR);
        }
        id = admin.create("Index", "IDX", sortedTokens, sortedWeights, fee_, address(0), 0);
        admin.start(id, sortedAmounts, shares_, FAR);
        share = _share(id);
    }

    /// @dev Executes a single real exact-in swap on pool `id`, minting `amountIn` of `tokenIn`
    /// to this harness first so any token decimal scale works without pre-funding.
    function _swapOnPool(uint256 id, address tokenIn, address tokenOut, uint256 amountIn)
        internal
        returns (uint256 amountOut)
    {
        MockERC20(tokenIn).mint(address(this), amountIn);
        MockERC20(tokenIn).approve(address(pools), FAR);
        IIndexPools.Step[] memory steps = new IIndexPools.Step[](1);
        steps[0] = IIndexPools.Step({
            id: id,
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            amount: amountIn,
            exactIn: true,
            limit: 0
        });
        (, uint256[] memory amountsOut) = pools.swap(steps, address(this), FAR);
        amountOut = amountsOut[0];
    }

    /// @dev Accrues real swap fees on every token of pool `id` via `rounds` paired round-trip
    /// swaps scaled by relative weights so outflow stays below `bps` and spot prices stay near
    /// equilibrium.
    function _accruePoolFees(uint256 id, uint256 rounds, uint256 bps) internal {
        address[] memory list = pools.tokens(id);
        uint256[] memory wts = pools.weights(id);
        uint256 count = list.length;
        for (uint256 r; r < rounds; r++) {
            for (uint256 i; i < count; i++) {
                uint256 next = (i + 1) % count;
                uint256 amountIn = pools.balances(id)[i] * bps / 10_000;
                if (wts[i] > wts[next]) amountIn = amountIn * wts[next] / wts[i];
                uint256 out = _swapOnPool(id, list[i], list[next], amountIn);
                _swapOnPool(id, list[next], list[i], out);
            }
        }
    }

    /// @dev Returns uncollected fees owed to `holder` in `token` on pool `id`.
    function _earnedToken(uint256 id, address holder, address token)
        internal
        view
        returns (uint256)
    {
        address[] memory list = pools.feeTokens(id);
        uint256[] memory owed = pools.earned(id, holder);
        for (uint256 i; i < list.length; i++) {
            if (list[i] == token) return owed[i];
        }
        return 0;
    }

    /// @dev Moves pool `id`'s spot price by swapping `bps` of `tokenIn`'s balance into `tokenOut`,
    /// depressing `tokenIn` relative to `tokenOut` so subsequent swaps in that direction face real
    /// price impact against the oracle.
    function _skewPool(uint256 id, address tokenIn, address tokenOut, uint256 bps)
        internal
        returns (uint256 amountOut)
    {
        address[] memory list = pools.tokens(id);
        uint256[] memory bals = pools.balances(id);
        for (uint256 i; i < list.length; i++) {
            if (list[i] == tokenIn) {
                return _swapOnPool(id, tokenIn, tokenOut, bals[i] * bps / 10_000);
            }
        }
        revert("token not in pool");
    }
}
