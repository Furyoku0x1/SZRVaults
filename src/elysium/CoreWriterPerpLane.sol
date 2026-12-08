// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { CoreWriterLib } from "./CoreWriterLib.sol";
import { IPerpExecutionLane } from "../interfaces/IPerpExecutionLane.sol";

/// @notice Dedicated `IPerpExecutionLane` backed by HyperCore `CoreWriter` (`0x3333...3333`).
/// @dev Each instance owns an isolated HyperCore perp account (`perpAccount() == address(this)`)
/// and accepts calls only from its bound strategy. Swap this contract for an `ElysiumPerpLane`
/// once Kinetiq activates native `ElysiumCoreWriter` on Elysium.
contract CoreWriterPerpLane is IPerpExecutionLane, ReentrancyGuard {
    using SafeTransferLib for address;

    address public immutable coreWriter;
    address public immutable coreBridgeTarget;
    uint64 public immutable coreUsdcToken;
    address public immutable deployer;

    address public strategy;

    error ZeroAddress();
    error NotDeployer();
    error AlreadyBound();
    error NotStrategy();
    error ZeroAmount();

    event StrategyBound(address indexed strategy);
    event MarginDeposited(address indexed fundingToken, uint256 amount, uint64 usd6);
    event OrderSubmitted(
        bytes32 indexed intentId, uint32 asset, bool isBuy, uint64 sz, uint64 px
    );
    event MarginWithdrawRequested(uint64 usd6, address indexed recipient);
    event SpotMoved(uint64 usd6, bool toPerp);

    constructor(address coreWriter_, address coreBridgeTarget_, uint64 coreUsdcToken_) {
        if (coreBridgeTarget_ == address(0)) revert ZeroAddress();
        coreWriter = coreWriter_ == address(0) ? CoreWriterLib.CORE_WRITER : coreWriter_;
        coreBridgeTarget = coreBridgeTarget_;
        coreUsdcToken = coreUsdcToken_;
        deployer = msg.sender;
    }

    modifier onlyStrategy() {
        if (msg.sender != strategy) revert NotStrategy();
        _;
    }

    function bindStrategy(address strategy_) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (strategy != address(0)) revert AlreadyBound();
        if (strategy_ == address(0)) revert ZeroAddress();
        strategy = strategy_;
        emit StrategyBound(strategy_);
    }

    function perpAccount() external view returns (address) {
        return address(this);
    }

    function depositMargin(address fundingToken, uint256 amount, uint64 usd6)
        external
        nonReentrant
        onlyStrategy
    {
        if (fundingToken == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (usd6 == 0) revert ZeroAmount();
        // HyperCore credits the `from` of the bridge transfer, so it must be this lane (the
        // perp account), not the strategy.
        fundingToken.safeTransferFrom(msg.sender, address(this), amount);
        fundingToken.safeTransfer(coreBridgeTarget, amount);
        CoreWriterLib.send(coreWriter, CoreWriterLib.encodeUsdClassTransfer(usd6, true));
        emit MarginDeposited(fundingToken, amount, usd6);
    }

    function submitOrder(PerpOrder calldata order)
        external
        nonReentrant
        onlyStrategy
        returns (bytes32 intentId)
    {
        if (order.sz == 0) revert ZeroAmount();
        bytes memory action = CoreWriterLib.encodeLimitOrder(
            order.asset,
            order.isBuy,
            order.limitPx,
            order.sz,
            order.reduceOnly,
            order.tif,
            order.cloid
        );
        CoreWriterLib.send(coreWriter, action);
        intentId = keccak256(abi.encode(address(this), order.cloid, block.number));
        emit OrderSubmitted(intentId, order.asset, order.isBuy, order.sz, order.limitPx);
    }

    function withdrawMargin(uint64 usd6, address recipient) external nonReentrant onlyStrategy {
        if (usd6 == 0) revert ZeroAmount();
        if (recipient == address(0)) revert ZeroAddress();
        // Move USDC from perp class to spot class, then spotSend to the EVM bridge target.
        CoreWriterLib.send(coreWriter, CoreWriterLib.encodeUsdClassTransfer(usd6, false));
        // HyperCore spot USDC uses 8 decimals (1e8) whereas perp USD transfers use 6 (1e6).
        uint64 spotWei = usd6 * 100;
        CoreWriterLib.send(
            coreWriter, CoreWriterLib.encodeSpotSend(coreBridgeTarget, coreUsdcToken, spotWei)
        );
        emit MarginWithdrawRequested(usd6, recipient);
    }

    /// @inheritdoc IPerpExecutionLane
    /// @dev A HyperCore `spotSend` to the bridge credits the sender on the EVM, which is this
    /// lane, so withdrawn margin lands here and is forwarded on request.
    function claimWithdrawn(address token, address recipient)
        external
        nonReentrant
        onlyStrategy
        returns (uint256 amount)
    {
        if (recipient == address(0)) revert ZeroAddress();
        amount = token.balanceOf(address(this));
        if (amount != 0) token.safeTransfer(recipient, amount);
    }

    /// @inheritdoc IPerpExecutionLane
    function moveSpot(uint64 usd6, bool toPerp) external nonReentrant onlyStrategy {
        if (usd6 == 0) revert ZeroAmount();
        if (toPerp) {
            CoreWriterLib.send(coreWriter, CoreWriterLib.encodeUsdClassTransfer(usd6, true));
        } else {
            CoreWriterLib.send(
                coreWriter,
                CoreWriterLib.encodeSpotSend(coreBridgeTarget, coreUsdcToken, usd6 * 100)
            );
        }
        emit SpotMoved(usd6, toPerp);
    }
}
