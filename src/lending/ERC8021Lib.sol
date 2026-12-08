// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IMorpho, IMorphoVault } from "../interfaces/IMorpho.sol";

/// @notice ERC-8021 trailing-calldata builder attribution encoder & call helpers for Longbow
/// Finance (`https://www.longbow.finance/builders`) and compatible Morpho Vault V2 / Morpho Blue
/// integrations on Robinhood Chain.
/// @dev Suffix wire format (schema 1):
///      `[code ASCII bytes] || uint8(code.length) || uint8(0x01) || bytes16(0x8021...8021)`.
///      Trailing calldata bytes are ignored by the EVM ABI decoder, so execution is unchanged
///      while Longbow's indexer attributes every vault deposit and loan repayment to the builder.
library ERC8021Lib {
    uint8 internal constant SCHEMA_V1 = 1;
    uint256 internal constant MIN_CODE_LEN = 3;
    uint256 internal constant MAX_CODE_LEN = 24;
    bytes16 internal constant MARKER = 0x80218021802180218021802180218021;

    error InvalidBuilderCode();
    error InvalidReturnData();

    /// @notice Encodes an ERC-8021 schema-1 suffix from an ASCII builder code (`[A-Za-z0-9_-]`,
    /// length 3..24). Returns empty bytes when `code` is empty (attribution disabled).
    function encodeSuffix(string memory code) internal pure returns (bytes memory) {
        bytes memory raw = bytes(code);
        uint256 len = raw.length;
        if (len == 0) return "";
        if (len < MIN_CODE_LEN) revert InvalidBuilderCode();
        if (len > MAX_CODE_LEN) revert InvalidBuilderCode();
        for (uint256 i; i < len; i++) {
            if (!_isValidChar(raw[i])) revert InvalidBuilderCode();
        }
        return abi.encodePacked(raw, uint8(len), SCHEMA_V1, MARKER);
    }

    /// @notice Calls `IMorphoVault(vault).deposit(assets, receiver)` with optional ERC-8021
    /// trailing calldata suffix. Bubbles target reverts.
    function depositVault(address vault, uint256 assets, address receiver, bytes memory suffix)
        internal
        returns (uint256 shares)
    {
        if (suffix.length == 0) return IMorphoVault(vault).deposit(assets, receiver);
        bytes memory payload =
            bytes.concat(abi.encodeCall(IMorphoVault.deposit, (assets, receiver)), suffix);
        (bool ok, bytes memory ret) = vault.call(payload);
        if (!ok) _bubbleRevert(ret);
        if (ret.length < 32) revert InvalidReturnData();
        return abi.decode(ret, (uint256));
    }

    /// @notice Non-reverting `deposit` with optional ERC-8021 suffix for overflow lending vaults.
    function tryDepositVault(
        address vault,
        uint256 assets,
        address receiver,
        bytes memory suffix
    ) internal returns (bool ok, uint256 shares) {
        bytes memory payload = bytes.concat(
            abi.encodeCall(IMorphoVault.deposit, (assets, receiver)), suffix
        );
        bytes memory ret;
        (ok, ret) = vault.call(payload);
        if (!ok) return (false, 0);
        if (ret.length < 32) return (false, 0);
        return (true, abi.decode(ret, (uint256)));
    }

    /// @notice Calls `IMorpho(morpho).repay(...)` with optional ERC-8021 trailing calldata suffix.
    function repayMorpho(
        address morpho,
        IMorpho.MarketParams memory mp,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        bytes memory suffix
    ) internal returns (uint256 repaidAssets, uint256 repaidShares) {
        if (suffix.length == 0) {
            return IMorpho(morpho).repay(mp, assets, shares, onBehalf, "");
        }
        bytes memory payload = bytes.concat(
            abi.encodeCall(IMorpho.repay, (mp, assets, shares, onBehalf, "")), suffix
        );
        (bool ok, bytes memory ret) = morpho.call(payload);
        if (!ok) _bubbleRevert(ret);
        if (ret.length < 64) revert InvalidReturnData();
        return abi.decode(ret, (uint256, uint256));
    }

    function _isValidChar(bytes1 ch) private pure returns (bool) {
        if (ch >= 0x30) {
            if (ch <= 0x39) return true; // '0'-'9'
        }
        if (ch >= 0x41) {
            if (ch <= 0x5A) return true; // 'A'-'Z'
        }
        if (ch >= 0x61) {
            if (ch <= 0x7A) return true; // 'a'-'z'
        }
        if (ch == 0x5F) return true; // '_'
        if (ch == 0x2D) return true; // '-'
        return false;
    }

    function _bubbleRevert(bytes memory ret) private pure {
        if (ret.length == 0) revert InvalidReturnData();
        assembly {
            revert(add(ret, 32), mload(ret))
        }
    }
}
