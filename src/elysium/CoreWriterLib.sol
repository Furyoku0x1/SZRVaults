// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ICoreWriter } from "../interfaces/ICoreWriter.sol";

/// @notice Encoders and dispatchers for HyperCore `CoreWriter` (`0x3333...3333`) raw actions.
/// @dev Wire format: `[uint8 version = 1][uint24 big-endian actionId][abi.encode(params)]`.
/// Actions execute asynchronously on HyperCore after the EVM block completes.
library CoreWriterLib {
    address internal constant CORE_WRITER = 0x3333333333333333333333333333333333333333;

    uint8 internal constant ENCODING_VERSION = 1;

    uint24 internal constant ACTION_LIMIT_ORDER = 1;
    uint24 internal constant ACTION_VAULT_TRANSFER = 2;
    uint24 internal constant ACTION_TOKEN_DELEGATE = 3;
    uint24 internal constant ACTION_STAKING_DEPOSIT = 4;
    uint24 internal constant ACTION_STAKING_WITHDRAW = 5;
    uint24 internal constant ACTION_SPOT_SEND = 6;
    uint24 internal constant ACTION_USD_CLASS_TRANSFER = 7;
    uint24 internal constant ACTION_CANCEL_ORDER = 10;
    uint24 internal constant ACTION_CANCEL_BY_CLOID = 11;

    uint8 internal constant TIF_ALO = 1;
    uint8 internal constant TIF_GTC = 2;
    uint8 internal constant TIF_IOC = 3;

    function encodeLimitOrder(
        uint32 asset,
        bool isBuy,
        uint64 limitPx,
        uint64 sz,
        bool reduceOnly,
        uint8 tif,
        uint128 cloid
    ) internal pure returns (bytes memory) {
        return _pack(
            ACTION_LIMIT_ORDER, abi.encode(asset, isBuy, limitPx, sz, reduceOnly, tif, cloid)
        );
    }

    function encodeVaultTransfer(address vault, bool isDeposit, uint64 usd)
        internal
        pure
        returns (bytes memory)
    {
        return _pack(ACTION_VAULT_TRANSFER, abi.encode(vault, isDeposit, usd));
    }

    function encodeTokenDelegate(address validator, uint64 amountWei, bool isUndelegate)
        internal
        pure
        returns (bytes memory)
    {
        return _pack(ACTION_TOKEN_DELEGATE, abi.encode(validator, amountWei, isUndelegate));
    }

    function encodeStakingDeposit(uint64 amountWei) internal pure returns (bytes memory) {
        return _pack(ACTION_STAKING_DEPOSIT, abi.encode(amountWei));
    }

    function encodeStakingWithdraw(uint64 amountWei) internal pure returns (bytes memory) {
        return _pack(ACTION_STAKING_WITHDRAW, abi.encode(amountWei));
    }

    function encodeSpotSend(address destination, uint64 token, uint64 amountWei)
        internal
        pure
        returns (bytes memory)
    {
        return _pack(ACTION_SPOT_SEND, abi.encode(destination, token, amountWei));
    }

    function encodeUsdClassTransfer(uint64 ntl, bool toPerp)
        internal
        pure
        returns (bytes memory)
    {
        return _pack(ACTION_USD_CLASS_TRANSFER, abi.encode(ntl, toPerp));
    }

    function encodeCancelOrder(uint32 asset, uint64 oid) internal pure returns (bytes memory) {
        return _pack(ACTION_CANCEL_ORDER, abi.encode(asset, oid));
    }

    function encodeCancelByCloid(uint32 asset, uint128 cloid)
        internal
        pure
        returns (bytes memory)
    {
        return _pack(ACTION_CANCEL_BY_CLOID, abi.encode(asset, cloid));
    }

    /// @notice Rounds a 1e8-scaled size down to the asset's lot (`10^-szDecimals`).
    /// @dev Callers validate `szDecimals <= 8`.
    function quantizeSz(uint256 rawSz, uint8 szDecimals) internal pure returns (uint256) {
        uint256 lot = 10 ** (8 - szDecimals);
        return rawSz / lot * lot;
    }

    /// @notice Rounds a 1e8-scaled price to HyperCore's tick rules: at most 5 significant
    /// figures and at most `maxDecimals - szDecimals` decimals (`maxDecimals` is 6 for perps,
    /// 8 for spot). Callers validate `szDecimals <= maxDecimals <= 8`.
    function quantizePx(uint256 rawPx, uint8 szDecimals, uint8 maxDecimals, bool roundUp)
        internal
        pure
        returns (uint256 px)
    {
        uint256 step = 10 ** (8 - (maxDecimals - szDecimals));
        uint256 sigStep = 1;
        for (uint256 rest = rawPx; rest >= 100_000; rest /= 10) {
            sigStep *= 10;
        }
        if (sigStep > step) step = sigStep;
        px = rawPx / step * step;
        if (roundUp) {
            if (px != rawPx) px += step;
        }
    }

    function send(address writer, bytes memory action) internal {
        ICoreWriter(writer).sendRawAction(action);
    }

    function _pack(uint24 actionId, bytes memory payload) private pure returns (bytes memory) {
        return bytes.concat(bytes1(ENCODING_VERSION), bytes3(actionId), payload);
    }
}
