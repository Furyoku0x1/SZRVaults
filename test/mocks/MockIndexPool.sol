// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IIndexPoolFactory } from "../../src/interfaces/IIndexPoolFactory.sol";

interface IMockDecimals {
    function decimals() external view returns (uint8);
}

/// @notice Test mock for `IndexPoolFactory` from `~/SZR`.
contract MockIndexPoolFactory is IIndexPoolFactory {
    mapping(address pool => bool) public isPool;

    function registerPool(address pool, bool valid) external {
        isPool[pool] = valid;
    }
}

/// @notice Test mock matching `~/SZR/src/index/IndexPool.sol` behaviour for vault/strategy tests.
/// @dev Uses deterministic USD reference prices + configurable swap discount/skew so tests can
/// simulate normal fees, dust refusal (`MIN_TRADE`), sandwich distortion, `growthIndex()` dips,
/// and unreadable/reverting pool states.
contract MockIndexPool is ERC20 {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    uint256 public constant MIN_START_SHARES = 1e12;
    uint256 public constant MIN_TRADE = 1e6;

    bool public started = true;
    uint256 public swapFee;
    address[] internal tokenList;
    uint256[] internal weightList;
    uint256[] internal scaleList;
    mapping(address token => uint256) internal slot;
    uint256[] internal stored;

    uint256 internal currentGrowthIndex;
    bool public revertGrowthIndex;
    mapping(address token => uint256) public refPriceWad;
    /// Discount applied to swap output in bps (0 = fair refPrice minus swapFee; >0 simulates
    /// unfavorable pool skew / sandwiching).
    uint256 public swapSkewBps;

    error UnknownToken();
    error TradeTooSmall();
    error Slippage();
    error GrowthUnreadable();

    constructor(
        address[] memory tokens_,
        uint256[] memory weights_,
        uint256[] memory initialBalances_,
        uint256 initialShares_,
        uint256 swapFee_
    ) {
        swapFee = swapFee_;
        for (uint256 index; index < tokens_.length; index++) {
            uint8 dec = IMockDecimals(tokens_[index]).decimals();
            tokenList.push(tokens_[index]);
            weightList.push(weights_[index]);
            scaleList.push(10 ** (18 - dec));
            slot[tokens_[index]] = index + 1;
            stored.push(initialBalances_[index]);
            refPriceWad[tokens_[index]] = 1e18;
        }
        currentGrowthIndex = 1e18;
        _mint(msg.sender, initialShares_);
    }

    function name() public pure override returns (string memory) {
        return "Mock Index Share";
    }

    function symbol() public pure override returns (string memory) {
        return "mIDX";
    }

    function setRefPrice(address token, uint256 priceWad) external {
        refPriceWad[token] = priceWad;
    }

    function setGrowthIndex(uint256 next) external {
        currentGrowthIndex = next;
    }

    function setRevertGrowthIndex(bool flag) external {
        revertGrowthIndex = flag;
    }

    function setSwapSkewBps(uint256 bps) external {
        swapSkewBps = bps;
    }

    function mintShares(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function burnShares(address from, uint256 amount) external {
        _burn(from, amount);
    }

    function syncStoredBalances() external {
        for (uint256 index; index < tokenList.length; index++) {
            stored[index] = tokenList[index].balanceOf(address(this));
        }
    }

    function tokens() external view returns (address[] memory) {
        return tokenList;
    }

    function weights() external view returns (uint256[] memory) {
        return weightList;
    }

    function balances() external view returns (uint256[] memory) {
        return stored;
    }

    function growthIndex() external view returns (uint256) {
        if (revertGrowthIndex) revert GrowthUnreadable();
        return currentGrowthIndex;
    }

    function previewJoin(uint256 shares) external view returns (uint256[] memory amounts) {
        uint256 supply = totalSupply();
        amounts = new uint256[](tokenList.length);
        for (uint256 index; index < tokenList.length; index++) {
            amounts[index] = stored[index].fullMulDivUp(shares, supply);
        }
    }

    function previewExit(uint256 shares) external view returns (uint256[] memory amounts) {
        uint256 supply = totalSupply();
        amounts = new uint256[](tokenList.length);
        for (uint256 index; index < tokenList.length; index++) {
            amounts[index] = stored[index].fullMulDiv(shares, supply);
        }
    }

    function quoteSwap(address tokenIn, address tokenOut, uint256 amount, bool exactIn)
        public
        view
        returns (uint256 amountIn, uint256 amountOut)
    {
        uint256 indexIn = _index(tokenIn);
        uint256 indexOut = _index(tokenOut);
        if (!exactIn) revert TradeTooSmall();
        if (amount * scaleList[indexIn] < MIN_TRADE) revert TradeTooSmall();
        amountIn = amount;
        uint256 afterFee = amount - amount.mulWadUp(swapFee);
        uint256 usdWad = (afterFee * scaleList[indexIn]).mulWad(refPriceWad[tokenIn]);
        uint256 outWad = usdWad.divWad(refPriceWad[tokenOut]);
        outWad = outWad * (10_000 - swapSkewBps) / 10_000;
        amountOut = outWad / scaleList[indexOut];
        if (amountOut == 0) revert TradeTooSmall();
    }

    function join(uint256 shares, uint256[] calldata maxIn, uint256) external {
        uint256 supply = totalSupply();
        for (uint256 index; index < tokenList.length; index++) {
            uint256 amount = stored[index].fullMulDivUp(shares, supply);
            if (amount > maxIn[index]) revert Slippage();
            tokenList[index].safeTransferFrom(msg.sender, address(this), amount);
            stored[index] += amount;
        }
        _mint(msg.sender, shares);
    }

    function exit(uint256 shares, uint256[] calldata minOut, address[] calldata, uint256)
        external
    {
        uint256 supply = totalSupply();
        _burn(msg.sender, shares);
        for (uint256 index; index < tokenList.length; index++) {
            uint256 amount = stored[index].fullMulDiv(shares, supply);
            if (amount < minOut[index]) revert Slippage();
            stored[index] -= amount;
            if (amount != 0) tokenList[index].safeTransfer(msg.sender, amount);
        }
    }

    function claim(address) external pure returns (uint256) {
        return 0;
    }

    function swap(
        address tokenIn,
        address tokenOut,
        uint256 amount,
        bool exactIn,
        uint256 limit,
        address recipient,
        uint256
    ) external returns (uint256 amountIn, uint256 amountOut) {
        (amountIn, amountOut) = quoteSwap(tokenIn, tokenOut, amount, exactIn);
        if (amountOut < limit) revert Slippage();
        uint256 indexIn = _index(tokenIn);
        uint256 indexOut = _index(tokenOut);
        tokenIn.safeTransferFrom(msg.sender, address(this), amountIn);
        stored[indexIn] += amountIn;
        stored[indexOut] -= amountOut;
        tokenOut.safeTransfer(recipient, amountOut);
    }

    function _index(address token) internal view returns (uint256) {
        uint256 found = slot[token];
        if (found == 0) revert UnknownToken();
        return found - 1;
    }
}
