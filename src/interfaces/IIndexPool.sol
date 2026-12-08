// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Minimal interface for `IndexPool` deployed from `~/SZR/src/index/IndexPool.sol`.
interface IIndexPool {
    function MIN_START_SHARES() external view returns (uint256);
    function started() external view returns (bool);
    function swapFee() external view returns (uint256);
    function tokens() external view returns (address[] memory);
    function weights() external view returns (uint256[] memory);
    function balances() external view returns (uint256[] memory);
    function totalSupply() external view returns (uint256);
    function balanceOf(address account) external view returns (uint256);
    function growthIndex() external view returns (uint256);

    function previewJoin(uint256 shares) external view returns (uint256[] memory amounts);
    function previewExit(uint256 shares) external view returns (uint256[] memory amounts);
    function quoteSwap(address tokenIn, address tokenOut, uint256 amount, bool exactIn)
        external
        view
        returns (uint256 amountIn, uint256 amountOut);

    function join(uint256 shares, uint256[] calldata maxIn, uint256 deadline) external;
    function exit(
        uint256 shares,
        uint256[] calldata minOut,
        address[] calldata deferring,
        uint256 deadline
    ) external;
    function claim(address token) external returns (uint256 amount);
    function swap(
        address tokenIn,
        address tokenOut,
        uint256 amount,
        bool exactIn,
        uint256 limit,
        address recipient,
        uint256 deadline
    ) external returns (uint256 amountIn, uint256 amountOut);

    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
}
