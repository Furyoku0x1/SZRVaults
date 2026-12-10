// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { ISwapAdapter } from "../interfaces/ISwapAdapter.sol";

/// @notice Allowlisted external DEX router / RFQ aggregator `ISwapAdapter` (e.g. 0x RFQ on
/// Robinhood Chain, Odos, or Universal Router).
/// @dev Enforces router allowlisting, exact per-swap approval reset to 0, actual `tokenOut`
/// balance-delta verification against `minAmountOut`, and full refund of any unspent `tokenIn`.
/// `swapData` is `abi.encode(address router, bytes routerCalldata)`.
contract RouterSwapAdapter is ISwapAdapter, ReentrancyGuard {
    using SafeTransferLib for address;

    address public admin;
    address public nominee;
    bool public frozen;
    mapping(address router => bool) public allowedRouters;

    error NotAdmin();
    error ZeroAddress();
    error ZeroAmount();
    error SameToken();
    error RouterNotAllowed();
    error AllowlistFrozen();
    error SwapCallFailed();
    error InsufficientOutput(uint256 actual, uint256 minimum);
    error RouteNotFixed();

    event AdminNominated(address indexed next);
    event AdminSet(address indexed next);
    event RouterAllowed(address indexed router, bool allowed);
    event AllowlistLocked();

    constructor(address admin_) {
        if (admin_ == address(0)) revert ZeroAddress();
        admin = admin_;
    }

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin();
        _;
    }

    function nominateAdmin(address next) external onlyAdmin {
        nominee = next;
        emit AdminNominated(next);
    }

    function acceptAdmin() external {
        if (msg.sender != nominee) revert NotAdmin();
        admin = msg.sender;
        nominee = address(0);
        emit AdminSet(msg.sender);
    }

    function setRouter(address router, bool allowed) external onlyAdmin {
        if (frozen) revert AllowlistFrozen();
        if (router == address(0)) revert ZeroAddress();
        allowedRouters[router] = allowed;
        emit RouterAllowed(router, allowed);
    }

    /// @notice One-way lock preventing any future changes to `allowedRouters`.
    function freezeAllowlist() external onlyAdmin {
        if (frozen) revert AllowlistFrozen();
        frozen = true;
        emit AllowlistLocked();
    }

    /// @inheritdoc ISwapAdapter
    function swap(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient,
        bytes calldata swapData
    ) external nonReentrant returns (uint256 amountOut) {
        if (tokenIn == address(0)) revert ZeroAddress();
        if (tokenOut == address(0)) revert ZeroAddress();
        if (recipient == address(0)) revert ZeroAddress();
        if (tokenIn == tokenOut) revert SameToken();
        if (amountIn == 0) revert ZeroAmount();

        (address router, bytes memory callData) = abi.decode(swapData, (address, bytes));
        if (!allowedRouters[router]) revert RouterNotAllowed();

        uint256 inBefore = tokenIn.balanceOf(address(this));
        tokenIn.safeTransferFrom(msg.sender, address(this), amountIn);
        uint256 receivedIn = tokenIn.balanceOf(address(this)) - inBefore;

        amountOut = _callRouter(router, tokenIn, tokenOut, receivedIn, callData);
        if (amountOut < minAmountOut) revert InsufficientOutput(amountOut, minAmountOut);

        tokenOut.safeTransfer(recipient, amountOut);

        uint256 inAfter = tokenIn.balanceOf(address(this));
        if (inAfter > inBefore) tokenIn.safeTransfer(msg.sender, inAfter - inBefore);
    }

    /// @inheritdoc ISwapAdapter
    /// @dev Router calldata embeds the amount and is built per swap, so it can never be a fixed
    /// route. This keeps the adapter off permissionless harvest paths.
    function checkRoute(address, address, bytes calldata) external pure {
        revert RouteNotFixed();
    }

    function _callRouter(
        address router,
        address tokenIn,
        address tokenOut,
        uint256 receivedIn,
        bytes memory callData
    ) internal returns (uint256 amountOut) {
        uint256 outBefore = tokenOut.balanceOf(address(this));
        tokenIn.safeApproveWithRetry(router, receivedIn);
        (bool ok,) = router.call(callData);
        tokenIn.safeApprove(router, 0);
        if (!ok) revert SwapCallFailed();
        uint256 outAfter = tokenOut.balanceOf(address(this));
        if (outAfter > outBefore) amountOut = outAfter - outBefore;
    }
}
