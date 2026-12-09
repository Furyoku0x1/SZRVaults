// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Shared read/cash/claim/sale interface across all three immutable Forecast Protocol
/// kernels on Base mainnet (chain ID 8453):
/// - 24/7 Crypto Long Vol (`0x924457D991A8CDc350AC07eb753bFcac0BB2B5cE`)
/// - Market-Hours Long Vol (`0x69e52e36Da9Db6F2FdDD3271cABcdd82D4023A13`)
/// - Short Vol / Butterfly (`0xC2Fe50704d0A2a61f5f4734DeF932ebd5B43f64E`)
/// Canonical Base USDC: `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913`
/// Protocol-Owned Vault: `0x3C7831639c353B1355a53E4A94Ec298D6C17B651`
interface IForecastCommon {
    struct Signature {
        address signer;
        bytes sig;
    }

    struct Sale {
        address account;
        uint64 market;
        uint256 minPrice;
        uint256 nonce;
        uint256 generation;
        uint256 deadline;
    }

    struct Receipt {
        address owner;
        uint256 end;
        uint256 collected;
    }

    function usdc() external view returns (address);
    function cashOf(address account) external view returns (uint256);
    function insideOf(uint64 marketId, address account) external view returns (uint256);
    function marketCount() external view returns (uint64);
    function issued(uint64 marketId) external view returns (uint256);
    function paidIn(uint64 marketId) external view returns (uint256);
    function available(uint64 marketId, uint256 receiptId) external view returns (uint256);
    function receipt(uint64 marketId, uint256 receiptId) external view returns (Receipt memory);

    function eip712Domain()
        external
        view
        returns (
            bytes1 fields,
            string memory name,
            string memory version,
            uint256 chainId,
            address verifyingContract,
            bytes32 salt,
            uint256[] memory extensions
        );

    function deposit(address account, uint256 amount) external;

    function withdraw(
        address account,
        address to,
        uint256 amount,
        uint256 nonce,
        uint256 generation,
        uint256 deadline,
        Signature calldata sig
    ) external;

    function queue(uint64 marketId, uint256 face) external returns (uint256 receiptId);
    function collect(uint64 marketId, uint256 receiptId) external;

    function sell(Sale calldata sale, uint256 inside, uint256 cash, Signature calldata sig)
        external;

    function revoke(
        address account,
        uint256 nonce,
        uint256 generation,
        uint256 deadline,
        Signature calldata sig
    ) external;

    function settle(
        bytes32 id,
        bytes calldata entryReport,
        bytes calldata exitReport,
        uint256 entryFee,
        uint256 exitFee,
        uint256 value
    ) external payable;
}

/// @notice Forecast 24/7 Crypto Long Vol kernel (`0x924457D991A8CDc350AC07eb753bFcac0BB2B5cE`).
interface IForecastLongVol247 is IForecastCommon {
    enum Side {
        Long,
        Short
    }

    struct Market {
        address source;
        uint64 alpha;
        uint32 lmax;
        bytes32 feed;
        uint32 delta;
    }

    struct Position {
        address owner;
        Side side;
        uint64 market;
        uint160 size;
        uint32 opened;
        uint32 lifetime;
        uint32 exit;
    }

    struct Order {
        address owner;
        uint64 market;
        bytes32 salt;
        Side side;
        uint96 fee;
        uint32 lifetime;
        uint256 generation;
        uint256 deadline;
    }

    function market(uint64 id) external view returns (Market memory);
    function position(bytes32 id) external view returns (Position memory);
    function open(Order calldata o, uint256 size, Signature calldata sig)
        external
        returns (bytes32 id);
    function close(
        bytes32 id,
        uint256 keep,
        uint256 generation,
        uint256 deadline,
        Signature calldata sig
    ) external;
}

/// @notice Forecast Market-Hours Equities Long Vol kernel
/// (`0x69e52e36Da9Db6F2FdDD3271cABcdd82D4023A13`). Differs from 24/7 by `close(..., replaces, ...)`
/// and `enter(id)`.
interface IForecastMarketHours is IForecastCommon {
    function market(uint64 id) external view returns (IForecastLongVol247.Market memory);
    function position(bytes32 id) external view returns (IForecastLongVol247.Position memory);
    function open(IForecastLongVol247.Order calldata o, uint256 size, Signature calldata sig)
        external
        returns (bytes32 id);
    function close(
        bytes32 id,
        uint256 keep,
        uint256 replaces,
        uint256 generation,
        uint256 deadline,
        Signature calldata sig
    ) external;
    function enter(bytes32 id) external;
}

/// @notice Forecast Short Vol (Butterfly) kernel (`0xC2Fe50704d0A2a61f5f4734DeF932ebd5B43f64E`).
interface IForecastButterfly is IForecastCommon {
    struct Market {
        address source;
        uint64 alpha;
        uint32 lmax;
        bytes32 feed;
        uint32 delta;
        uint32 lmin;
        uint64 bmin;
    }

    struct Position {
        address owner;
        uint8 side;
        uint64 market;
        uint160 size;
        uint32 opened;
        uint32 lifetime;
        uint32 exit;
        uint64 band;
    }

    struct Order {
        address owner;
        uint64 market;
        bytes32 salt;
        uint64 band;
        uint96 fee;
        uint32 lifetime;
        uint256 generation;
        uint256 deadline;
    }

    function market(uint64 id) external view returns (Market memory);
    function position(bytes32 id) external view returns (Position memory);
    function open(Order calldata o, uint256 win, Signature calldata sig)
        external
        returns (bytes32 id);
    function enter(bytes32 id) external;
}
