// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IForecastCommon } from "../interfaces/IForecast.sol";

/// @notice Exact 512-bit sizing and EIP-712 digest helpers matching Forecast Protocol's immutable
/// Base kernels (`Forecast.sol` 24/7, market-hours, and short-vol butterfly).
library ForecastMathLib {
    using FixedPointMathLib for uint256;

    uint256 internal constant SCALE = 1e18;
    uint256 internal constant PI_NUM = 103_993;
    uint256 internal constant PI_DEN = 33_102;

    bytes32 internal constant EIP712_DOMAIN_TYPEHASH = keccak256(
        "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
    );
    bytes32 internal constant SELL_TYPEHASH = keccak256(
        "Sell(address account,uint64 market,address buyer,uint256 minPrice,uint256 nonce,"
        "uint256 generation,uint256 deadline)"
    );

    error SizeOverflow();

    /// @notice Computes `S = floor(fee * 1e18 / (alpha * sqrt(lifetime)))` verified against
    /// Forecast's exact 512-bit predicate: `(S * alpha)^2 * L <= P^2 < ((S + 1) * alpha)^2 * L`.
    function computeLongVolSize(uint256 fee, uint256 lifetime, uint256 alpha)
        internal
        pure
        returns (uint256 size)
    {
        uint256 paid = fee * SCALE;
        uint256 sqL = FixedPointMathLib.sqrt(lifetime * 1e36);
        // paid < 2^156, sqL < 2^75 => fullMulDiv(paid, 1e18, sqL) / alpha is within +/-2.
        size = paid.fullMulDiv(SCALE, sqL) / alpha;
        if (size > paid) size = paid;

        // Step down if overestimated.
        while (size != 0) {
            if (!_belowLong(paid, size, alpha, lifetime)) break;
            unchecked {
                --size;
            }
        }
        // Step up if underestimated.
        while (size < paid) {
            if (_belowLong(paid, size + 1, alpha, lifetime)) break;
            unchecked {
                ++size;
            }
        }
    }

    /// @notice Computes `P = floor(2 * 103993 * fee * alpha * sqrt(lifetime) / (33102 * band))`
    /// verified against Forecast Butterfly's exact 512-bit predicate:
    /// `(c * P)^2 <= b^2 * L < (c * (P + 1))^2`.
    function computeButterflyWin(uint256 fee, uint256 lifetime, uint256 band, uint256 alpha)
        internal
        pure
        returns (uint256 win)
    {
        uint256 c = PI_DEN * band;
        uint256 b = 2 * PI_NUM * fee * alpha;
        uint256 bl = b * lifetime;
        uint256 sqL = FixedPointMathLib.sqrt(lifetime * 1e36);
        // b < 2^178, sqL < 2^75, c * 1e18 < 2^140 => safe 512-bit fullMulDiv.
        win = b.fullMulDiv(sqL, c * SCALE);

        while (win != 0) {
            if (!_belowButterfly(bl, b, c * win)) break;
            unchecked {
                --win;
            }
        }
        while (!_belowButterfly(bl, b, c * (win + 1))) {
            unchecked {
                ++win;
            }
        }
        if (win > type(uint128).max) revert SizeOverflow();
    }

    /// @notice Reads ERC-5267 `eip712Domain()` from any Forecast kernel and builds its exact
    /// EIP-712 domain separator.
    function domainSeparator(address kernel) internal view returns (bytes32) {
        (
            ,
            string memory name,
            string memory version,
            uint256 chainId,
            address verifyingContract,,
        ) = IForecastCommon(kernel).eip712Domain();
        return keccak256(
            abi.encode(
                EIP712_DOMAIN_TYPEHASH,
                keccak256(bytes(name)),
                keccak256(bytes(version)),
                chainId,
                verifyingContract
            )
        );
    }

    /// @notice Computes the exact EIP-712 digest Forecast's `sell()` verifies via ERC-1271.
    function sellDigest(
        address kernel,
        address account,
        uint64 marketId,
        address buyer,
        uint256 minPriceWad,
        uint256 nonce,
        uint256 deadline
    ) internal view returns (bytes32) {
        bytes32 structHash = keccak256(
            abi.encode(
                SELL_TYPEHASH,
                account,
                marketId,
                buyer,
                minPriceWad,
                nonce,
                uint256(0),
                deadline
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", domainSeparator(kernel), structHash));
    }

    function _belowLong(uint256 paid, uint256 sz, uint256 alpha, uint256 lifetime)
        private
        pure
        returns (bool)
    {
        uint256 at = sz * alpha;
        return _below(paid, paid, at * lifetime, at);
    }

    function _belowButterfly(uint256 bl, uint256 b, uint256 a) private pure returns (bool) {
        return _below(bl, b, a, a);
    }

    function _below(uint256 a, uint256 b, uint256 c, uint256 d) private pure returns (bool) {
        (uint256 abHigh, uint256 abLow) = _product(a, b);
        (uint256 cdHigh, uint256 cdLow) = _product(c, d);
        if (abHigh < cdHigh) return true;
        if (abHigh > cdHigh) return false;
        return abLow < cdLow;
    }

    function _product(uint256 a, uint256 b) private pure returns (uint256 high, uint256 low) {
        unchecked {
            low = a * b;
            uint256 mm = mulmod(a, b, type(uint256).max);
            high = mm - low - (mm < low ? 1 : 0);
        }
    }
}
