// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice The per-pool ERC-20 share of an `IndexPools` singleton.
interface IIndexShare {
    function pools() external view returns (address);
}

/// @notice The part of the `IndexPools` singleton (main contract plus its `IndexPoolsAux`
/// module, one address) that vaults, strategies and the zap use. Pools are addressed by id;
/// `idOf(share)` is zero for anything that is not one of its shares.
interface IIndexPools {
    struct Step {
        uint256 id;
        address tokenIn;
        address tokenOut;
        uint256 amount;
        bool exactIn;
        uint256 limit;
    }

    function idOf(address share) external view returns (uint256);
    function tokens(uint256 id) external view returns (address[] memory);
    /// Pool tokens, then each distinct extra token of its inner pools.
    function feeTokens(uint256 id) external view returns (address[] memory);
    function weights(uint256 id) external view returns (uint256[] memory);
    function balances(uint256 id) external view returns (uint256[] memory);
    function totalSupply(uint256 id) external view returns (uint256);
    function previewJoin(uint256 id, uint256 shares) external view returns (uint256[] memory);
    function previewExit(uint256 id, uint256 shares) external view returns (uint256[] memory);
    function quoteSwap(
        uint256 id,
        address tokenIn,
        address tokenOut,
        uint256 amount,
        bool exactIn
    ) external view returns (uint256 amountIn, uint256 amountOut);
    /// What `collect` would pay `holder` now, aligned with `feeTokens(id)`.
    function earned(uint256 id, address holder) external view returns (uint256[] memory);

    function join(uint256 id, uint256 shares, uint256[] calldata maxIn, uint256 deadline)
        external;
    function exit(
        uint256 id,
        uint256 shares,
        uint256[] calldata minOut,
        address[] calldata deferring,
        uint256 deadline
    ) external;
    function swap(Step[] calldata steps, address recipient, uint256 deadline)
        external
        returns (uint256[] memory amountsIn, uint256[] memory amountsOut);
    /// Pays `msg.sender` only; one failing token transfer reverts the whole call.
    function collect(uint256 id, address[] calldata tokenList)
        external
        returns (uint256[] memory amounts);
}
