// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Low-level reader for HyperCore / Elysium L1Read precompiles (`0x0800`..`0x0813`).
/// @dev Precompiles take raw ABI-encoded inputs with no 4-byte selector. Every call validates both
/// `success` and `returndatasize` so an inactive precompile returning empty bytes (e.g. pre-upgrade
/// Elysium) reverts instead of decoding zeros.
library HyperCorePrecompiles {
    address internal constant POSITION = 0x0000000000000000000000000000000000000800;
    address internal constant SPOT_BALANCE = 0x0000000000000000000000000000000000000801;
    address internal constant VAULT_EQUITY = 0x0000000000000000000000000000000000000802;
    address internal constant WITHDRAWABLE = 0x0000000000000000000000000000000000000803;
    address internal constant DELEGATOR_SUMMARY = 0x0000000000000000000000000000000000000805;
    address internal constant MARK_PX = 0x0000000000000000000000000000000000000806;
    address internal constant ORACLE_PX = 0x0000000000000000000000000000000000000807;
    address internal constant SPOT_PX = 0x0000000000000000000000000000000000000808;
    address internal constant L1_BLOCK_NUMBER = 0x0000000000000000000000000000000000000809;
    address internal constant PERP_ASSET_INFO = 0x000000000000000000000000000000000000080a;
    address internal constant BBO = 0x000000000000000000000000000000000000080e;
    address internal constant ACCOUNT_MARGIN_SUMMARY =
        0x000000000000000000000000000000000000080F;

    struct Position {
        int64 szi;
        uint64 entryNtl;
        int64 isolatedRawUsd;
        uint32 leverage;
        bool isIsolated;
    }

    struct AccountMarginSummary {
        int64 accountValue;
        uint64 marginUsed;
        uint64 ntlPos;
        int64 rawUsd;
    }

    struct PerpAssetInfo {
        string coin;
        uint32 marginTableId;
        uint8 szDecimals;
        uint8 maxLeverage;
        bool onlyIsolated;
    }

    struct SpotBalance {
        uint64 total;
        uint64 hold;
        uint64 entryNtl;
    }

    struct UserVaultEquity {
        uint64 equity;
        uint64 lockedUntilTimestamp;
    }

    struct DelegatorSummary {
        uint64 delegated;
        uint64 undelegated;
        uint64 totalPendingWithdrawal;
        uint64 nPendingWithdrawals;
    }

    struct Bbo {
        uint64 bid;
        uint64 ask;
    }

    error PrecompileCallFailed(address target);

    function position(address target, address user, uint16 perpAsset)
        internal
        view
        returns (Position memory)
    {
        bytes memory data = _read(target, abi.encode(user, perpAsset), 160);
        return abi.decode(data, (Position));
    }

    function withdrawable(address target, address user) internal view returns (uint64) {
        bytes memory data = _read(target, abi.encode(user), 32);
        return abi.decode(data, (uint64));
    }

    /// @dev HyperCore takes `(uint32 perpDexIndex, address user)`; index 0 is the main perp dex.
    /// The one-argument form is rejected by the live precompile.
    function accountMarginSummary(address target, address user)
        internal
        view
        returns (AccountMarginSummary memory)
    {
        bytes memory data = _read(target, abi.encode(uint32(0), user), 128);
        return abi.decode(data, (AccountMarginSummary));
    }

    function perpAssetInfo(address target, uint32 perpAsset)
        internal
        view
        returns (PerpAssetInfo memory)
    {
        bytes memory data = _read(target, abi.encode(perpAsset), 160);
        return abi.decode(data, (PerpAssetInfo));
    }

    function markPx(address target, uint32 assetIndex) internal view returns (uint64) {
        bytes memory data = _read(target, abi.encode(assetIndex), 32);
        return abi.decode(data, (uint64));
    }

    function oraclePx(address target, uint32 assetIndex) internal view returns (uint64) {
        bytes memory data = _read(target, abi.encode(assetIndex), 32);
        return abi.decode(data, (uint64));
    }

    function spotPx(address target, uint32 spotIndex) internal view returns (uint64) {
        bytes memory data = _read(target, abi.encode(spotIndex), 32);
        return abi.decode(data, (uint64));
    }

    function bbo(address target, uint32 assetIndex) internal view returns (Bbo memory) {
        bytes memory data = _read(target, abi.encode(assetIndex), 64);
        return abi.decode(data, (Bbo));
    }

    function spotBalance(address target, address user, uint64 token)
        internal
        view
        returns (SpotBalance memory)
    {
        bytes memory data = _read(target, abi.encode(user, token), 96);
        return abi.decode(data, (SpotBalance));
    }

    function vaultEquity(address target, address user, address vault)
        internal
        view
        returns (UserVaultEquity memory)
    {
        bytes memory data = _read(target, abi.encode(user, vault), 64);
        return abi.decode(data, (UserVaultEquity));
    }

    function delegatorSummary(address target, address user)
        internal
        view
        returns (DelegatorSummary memory)
    {
        bytes memory data = _read(target, abi.encode(user), 128);
        return abi.decode(data, (DelegatorSummary));
    }

    function l1BlockNumber(address target) internal view returns (uint64) {
        bytes memory data = _read(target, "", 32);
        return abi.decode(data, (uint64));
    }

    function _read(address target, bytes memory payload, uint256 minBytes)
        private
        view
        returns (bytes memory data)
    {
        bool ok;
        (ok, data) = target.staticcall(payload);
        if (!ok) revert PrecompileCallFailed(target);
        if (data.length < minBytes) revert PrecompileCallFailed(target);
    }
}
