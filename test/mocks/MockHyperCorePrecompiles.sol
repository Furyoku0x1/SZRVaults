// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { HyperCorePrecompiles } from "../../src/elysium/HyperCorePrecompiles.sol";
import { ICoreWriter } from "../../src/interfaces/ICoreWriter.sol";

/// @notice Mock for `position` precompile (`0x0800`).
contract MockPositionPrecompile {
    mapping(address user => mapping(uint16 asset => HyperCorePrecompiles.Position)) internal
        positions;

    function setPosition(
        address user,
        uint16 asset,
        int64 szi,
        uint64 entryNtl,
        int64 isolatedRawUsd,
        uint32 leverage,
        bool isIsolated
    ) external {
        positions[user][asset] = HyperCorePrecompiles.Position(
            szi, entryNtl, isolatedRawUsd, leverage, isIsolated
        );
    }

    fallback(bytes calldata input) external returns (bytes memory) {
        (address user, uint16 asset) = abi.decode(input, (address, uint16));
        return abi.encode(positions[user][asset]);
    }
}

/// @notice Mock for `withdrawable` precompile (`0x0803`).
contract MockWithdrawablePrecompile {
    mapping(address user => uint64) public withdrawables;

    function setWithdrawable(address user, uint64 amount) external {
        withdrawables[user] = amount;
    }

    fallback(bytes calldata input) external returns (bytes memory) {
        address user = abi.decode(input, (address));
        return abi.encode(withdrawables[user]);
    }
}

/// @notice Mock for `accountMarginSummary` precompile (`0x080f`).
contract MockMarginSummaryPrecompile {
    mapping(address user => HyperCorePrecompiles.AccountMarginSummary) internal summaries;

    function setSummary(
        address user,
        int64 accountValue,
        uint64 marginUsed,
        uint64 ntlPos,
        int64 rawUsd
    ) external {
        summaries[user] = HyperCorePrecompiles.AccountMarginSummary(
            accountValue, marginUsed, ntlPos, rawUsd
        );
    }

    fallback(bytes calldata input) external returns (bytes memory) {
        // The live precompile takes (perpDexIndex, user); a bare address reverts on chain.
        (, address user) = abi.decode(input, (uint32, address));
        return abi.encode(summaries[user]);
    }
}

/// @notice Mock for single-uint32-input price precompiles (`0x0806`, `0x0807`, `0x0808`).
contract MockUint64Precompile {
    mapping(uint32 asset => uint64) public prices;

    function setPrice(uint32 asset, uint64 price) external {
        prices[asset] = price;
    }

    fallback(bytes calldata input) external returns (bytes memory) {
        uint32 asset = abi.decode(input, (uint32));
        return abi.encode(prices[asset]);
    }
}

/// @notice Mock for `bbo` precompile (`0x080e`).
contract MockBboPrecompile {
    mapping(uint32 asset => HyperCorePrecompiles.Bbo) internal books;

    function setBbo(uint32 asset, uint64 bid, uint64 ask) external {
        books[asset] = HyperCorePrecompiles.Bbo(bid, ask);
    }

    fallback(bytes calldata input) external returns (bytes memory) {
        uint32 asset = abi.decode(input, (uint32));
        return abi.encode(books[asset]);
    }
}

/// @notice Mock for `spotBalance` precompile (`0x0801`).
contract MockSpotBalancePrecompile {
    mapping(address user => mapping(uint64 token => HyperCorePrecompiles.SpotBalance)) internal
        balances;

    function setSpotBalance(
        address user,
        uint64 token,
        uint64 total,
        uint64 hold,
        uint64 entryNtl
    ) external {
        balances[user][token] = HyperCorePrecompiles.SpotBalance(total, hold, entryNtl);
    }

    fallback(bytes calldata input) external returns (bytes memory) {
        (address user, uint64 token) = abi.decode(input, (address, uint64));
        return abi.encode(balances[user][token]);
    }
}

/// @notice Mock for `vaultEquity` precompile (`0x0802`).
contract MockVaultEquityPrecompile {
    mapping(address user => mapping(address vault => HyperCorePrecompiles.UserVaultEquity))
        internal equities;

    function setVaultEquity(
        address user,
        address vault,
        uint64 equity,
        uint64 lockedUntilTimestamp
    ) external {
        equities[user][vault] =
            HyperCorePrecompiles.UserVaultEquity(equity, lockedUntilTimestamp);
    }

    fallback(bytes calldata input) external returns (bytes memory) {
        (address user, address vault) = abi.decode(input, (address, address));
        return abi.encode(equities[user][vault]);
    }
}

/// @notice Mock for `delegatorSummary` precompile (`0x0805`).
contract MockDelegatorSummaryPrecompile {
    mapping(address user => HyperCorePrecompiles.DelegatorSummary) internal summaries;

    function setSummary(
        address user,
        uint64 delegated,
        uint64 undelegated,
        uint64 totalPendingWithdrawal,
        uint64 nPendingWithdrawals
    ) external {
        summaries[user] = HyperCorePrecompiles.DelegatorSummary(
            delegated, undelegated, totalPendingWithdrawal, nPendingWithdrawals
        );
    }

    fallback(bytes calldata input) external returns (bytes memory) {
        address user = abi.decode(input, (address));
        return abi.encode(summaries[user]);
    }
}

/// @notice Mock for `l1BlockNumber` precompile (`0x0809`).
contract MockL1BlockPrecompile {
    uint64 public blockNum;

    function setBlockNum(uint64 next) external {
        blockNum = next;
    }

    fallback(bytes calldata) external returns (bytes memory) {
        return abi.encode(blockNum);
    }
}

/// @notice Simulates an un-upgraded Elysium precompile address returning empty bytes.
contract MockEmptyPrecompile {
    fallback(bytes calldata) external returns (bytes memory) {
        return "";
    }
}

/// @notice Mock for `CoreWriter` (`0x3333...3333`) recording every dispatched raw action.
contract MockCoreWriter is ICoreWriter {
    struct RecordedAction {
        address sender;
        uint8 version;
        uint24 actionId;
        bytes payload;
        bytes raw;
    }

    RecordedAction[] internal actions;

    function sendRawAction(bytes calldata data) external {
        uint8 version = uint8(data[0]);
        uint24 actionId = (uint24(uint8(data[1])) << 16) | (uint24(uint8(data[2])) << 8)
            | uint24(uint8(data[3]));
        actions.push(
            RecordedAction({
                sender: msg.sender,
                version: version,
                actionId: actionId,
                payload: data[4:],
                raw: data
            })
        );
    }

    function actionCount() external view returns (uint256) {
        return actions.length;
    }

    function actionAt(uint256 index) external view returns (RecordedAction memory) {
        return actions[index];
    }
}
