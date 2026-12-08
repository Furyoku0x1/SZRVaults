// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Abstract HyperCore perpetual execution lane so `PerpRatchetStrategy` works across
/// canonical `CoreWriter`, Asyncium, and Kinetiq's upcoming native `ElysiumCoreWriter`.
interface IPerpExecutionLane {
    struct PerpOrder {
        uint32 asset;
        bool isBuy;
        uint64 limitPx;
        uint64 sz;
        bool reduceOnly;
        uint8 tif;
        uint128 cloid;
    }

    /// @notice HyperCore account address queried in read precompiles (`0x0800`/`0x0803`/`0x080f`).
    function perpAccount() external view returns (address);

    /// @notice Bridges EVM `fundingToken` to HyperCore and credits perp margin (`usd6` in 1e6).
    function depositMargin(address fundingToken, uint256 amount, uint64 usd6) external;

    /// @notice Dispatches a perpetual order intent on HyperCore.
    function submitOrder(PerpOrder calldata order) external returns (bytes32 intentId);

    /// @notice Initiates withdrawing `usd6` (1e6) from HyperCore perp margin back to `recipient`.
    function withdrawMargin(uint64 usd6, address recipient) external;

    /// @notice Forwards any `token` that has bridged back to the lane on the EVM to `recipient`.
    function claimWithdrawn(address token, address recipient) external returns (uint256 amount);

    /// @notice Recovery for USDC left in the lane's HyperCore spot balance by a failed async
    /// step: moves `usd6` to perp margin (`toPerp`) or bridges it back to the EVM.
    function moveSpot(uint64 usd6, bool toPerp) external;
}

/// @notice Optional async receipt callback implemented by strategies when paired with an
/// intent-callback execution lane (e.g. `ElysiumCoreWriter` or Asyncium).
interface IPerpExecutionCallback {
    enum ReceiptStatus {
        FILLED,
        PARTIAL,
        DROPPED,
        UNANSWERED
    }

    function onOrderReceipt(
        bytes32 intentId,
        uint128 cloid,
        ReceiptStatus status,
        uint64 filledSz,
        uint64 avgPx
    ) external;
}
