// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Minimal interface for Borro Markets `OptionsDesk`
/// (`0x198f8c5b5452eEa09A7b65bc0005B097546099fe` on Robinhood Chain).
interface IBorroOptionsDesk {
    struct Order {
        address maker;
        bytes32 series;
        bool isAsk;
        uint128 units;
        uint128 premium;
        uint128 locked;
        uint16 feeBps;
    }

    struct Series {
        address feed;
        uint64 expiry;
        uint128 strike;
        bool isCall;
        uint128 openUnits;
        uint128 lockedShares;
        uint128 minLockPerUnit;
        bool settled;
        uint128 settlePrice;
        uint128 payoutSharesPerUnit;
        uint128 payoutUsdgPerUnit;
    }

    function usdg() external view returns (address);
    function usdgVault() external view returns (address);
    function stocks(address feed)
        external
        view
        returns (address stockFeed, address vault, bool allowed);
    function balanceOf(address account, uint256 id) external view returns (uint256);
    function orderOf(uint256 id) external view returns (Order memory);
    function seriesOf(bytes32 id) external view returns (Series memory);
    function seriesIdOf(address feed, uint64 expiry, uint128 strike, bool isCall)
        external
        pure
        returns (bytes32);
    function expiryAfter(uint64 t) external view returns (uint64);

    function fillAsk(uint256 orderId, uint128 units, uint128 maxPremium) external;
    function postBid(
        address feed,
        uint64 expiry,
        uint128 strike,
        bool isCall,
        uint128 units,
        uint128 premium
    ) external returns (uint256 orderId);
    function cancel(uint256 orderId) external;
    function settle(bytes32 id, uint80 roundId) external;
    function claim(bytes32 id, uint256 units, bool asShares) external returns (uint256 paid);
}
