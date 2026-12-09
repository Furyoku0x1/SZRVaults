// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Chain-agnostic perpetual execution & state lane so `PerpRatchetStrategy` runs
/// unmodified on any EVM chain—backed by HyperCore `CoreWriter` / `ElysiumCoreWriter` on Elysium,
/// or any EVM perpetual venue adapter (GMX, Synthetix, Avantis, Ostium, etc.) on Robinhood Chain,
/// Arbitrum, Base, or other chains.
interface IPerpExecutionLane {
    struct MarginState {
        int64 accountValueUsd6;
        uint64 ntlPosUsd6;
        uint64 withdrawableUsd6;
    }

    struct PerpPrices {
        uint256 markPxWad;
        uint256 oraclePxWad;
    }

    struct PerpPosition {
        int64 szi;
        uint64 entryNtl;
        uint64 notionalUsd6;
        int64 isolatedRawUsd;
        uint32 leverage;
        bool isIsolated;
    }

    struct PerpOrder {
        uint32 asset;
        bool isBuy;
        uint64 limitPx;
        uint64 sz;
        bool reduceOnly;
        uint128 cloid;
    }

    /// @notice Account address representing this strategy's isolated perp margin account.
    function perpAccount() external view returns (address);

    /// @notice Live account equity, open notional, and free withdrawable margin (all 1e6 USD).
    function marginState() external view returns (MarginState memory);

    /// @notice Live venue mark price and reference oracle price for `asset` (both 1e18 WAD USD).
    function prices(uint32 asset) external view returns (PerpPrices memory);

    /// @notice Live open position snapshot for `asset`.
    function livePosition(uint32 asset) external view returns (PerpPosition memory);

    /// @notice Computes venue-quantized `(limitPx, sz)` for `notionalUsd6` respecting
    /// `maxOrderPremiumBps` and the venue's native tick / lot precision rules.
    function quoteOrder(
        uint32 asset,
        uint256 notionalUsd6,
        bool isBuy,
        uint16 maxOrderPremiumBps
    ) external view returns (uint64 limitPx, uint64 sz);

    /// @notice Credits EVM `fundingToken` (`amount`, `usd6` in 1e6) as isolated perp margin.
    function depositMargin(address fundingToken, uint256 amount, uint64 usd6) external;

    /// @notice Dispatches a perpetual order intent on the venue.
    function submitOrder(PerpOrder calldata order) external returns (bytes32 intentId);

    /// @notice Initiates withdrawing `usd6` (1e6) from perp margin back to `recipient`.
    function withdrawMargin(uint64 usd6, address recipient) external;

    /// @notice Forwards any settled `token` held by the lane on EVM to `recipient`.
    function claimWithdrawn(address token, address recipient) external returns (uint256 amount);

    /// @notice Optional recovery hook for funds stranded in an intermediate spot/escrow balance
    /// after a failed async transfer (`toPerp = true` moves to margin, `false` returns to EVM).
    function moveSpot(uint64 usd6, bool toPerp) external;
}

/// @notice Optional async receipt callback implemented by strategies when paired with an
/// intent-callback execution lane (e.g. `ElysiumCoreWriter`, Asyncium, or keeper-settled EVM
/// perpetuals).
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
