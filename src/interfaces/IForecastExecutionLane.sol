// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Chain-agnostic execution lane for Forecast Protocol options (Long, Short, Straddle, and
/// Short Vol Butterfly) across 24/7 crypto, market-hours equity, and butterfly kernels.
interface IForecastExecutionLane {
    enum KernelKind {
        LONG_VOL_247,
        LONG_VOL_MARKET_HOURS,
        SHORT_VOL_BUTTERFLY
    }

    enum Instrument {
        LONG,
        SHORT,
        STRADDLE,
        BUTTERFLY
    }

    struct MarketRef {
        KernelKind kind;
        address kernel;
        uint64 marketId;
    }

    function usdc() external view returns (address);
    function strategy() external view returns (address);

    function cashOf(address kernel) external view returns (uint256);
    function insideOf(address kernel, uint64 marketId) external view returns (uint256);
    function availableReceipt(address kernel, uint64 marketId, uint256 receiptId)
        external
        view
        returns (uint256);

    function validateMarket(MarketRef calldata m) external view returns (bool valid);

    /// @notice Whether a ticket with this `lifetime` and `band` is inside the market's limits.
    function validateTicket(MarketRef calldata m, uint32 lifetime, uint64 band)
        external
        view
        returns (bool valid);

    function depositCash(address kernel, uint256 amount) external;

    function openPosition(
        MarketRef calldata m,
        Instrument instrument,
        uint96 fee,
        uint32 lifetime,
        uint64 band
    ) external returns (bytes32 primaryId, bytes32 secondaryId);

    function closePosition(MarketRef calldata m, bytes32 positionId, uint256 keep) external;

    function queueInside(address kernel, uint64 marketId, uint256 face)
        external
        returns (uint256 receiptId);

    function collectReceipt(address kernel, uint64 marketId, uint256 receiptId)
        external
        returns (uint256 collected);

    function approveInsideSale(
        address kernel,
        uint64 marketId,
        address buyer,
        uint256 minPriceWad,
        uint256 deadline
    ) external returns (uint256 nonce, bytes32 digest);

    function revokeInsideSale(bytes32 digest) external returns (uint256 nonce);

    function withdrawCash(address kernel, uint256 amount, address to) external;
}
