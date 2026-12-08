// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IHyperCoreOracle } from "../interfaces/IHyperCoreOracle.sol";
import { IIndexPool } from "../interfaces/IIndexPool.sol";
import { IIndexPoolFactory } from "../interfaces/IIndexPoolFactory.sol";
import { IMorpho, IMorphoVault } from "../interfaces/IMorpho.sol";
import { ERC8021Lib } from "./ERC8021Lib.sol";

interface ICollateralToken {
    function decimals() external view returns (uint8);
}

/// @notice Zero-wrap self-repaying manager for Morpho Blue markets where an SZR `IndexPool` share
/// token is posted directly as collateral.
/// @dev Uses Morpho Blue's native `setAuthorization`. Tracks a monotonic `growthIndex()` high-water
/// mark per `(borrower, marketId)`, withdraws only the excess growth shares from Morpho collateral
/// (preserving the borrower's collateral invariant), converts them to `loanToken` under oracle
/// slippage bounds, repays the Morpho loan, and routes post-payoff surplus into an optional
/// ERC-4626 lending vault (e.g. Borro `bUSDG`).
contract MorphoCollateralRepayer is ReentrancyGuard {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    struct CollateralConfig {
        bool active;
        IHyperCoreOracle oracle;
        address overflowVault;
        uint16 maxSlippageBps;
        uint16 keeperBountyBps;
        uint256 minYieldShares;
        uint256 lastGrowthIndex;
        /// Collateral that has been posted since the last checkpoint. Collateral added later
        /// has earned nothing yet and must not be harvested as growth.
        uint256 lastCollateral;
    }

    uint256 public constant MIN_POOL_SUPPLY = 1e12;
    uint16 public constant MAX_SLIPPAGE_BPS = 2_000;
    uint16 public constant MAX_BOUNTY_BPS = 500;
    uint256 internal constant MORPHO_VIRTUAL_SHARES = 1e6;
    uint256 internal constant MORPHO_VIRTUAL_ASSETS = 1;

    IMorpho public immutable morpho;
    IIndexPoolFactory public immutable indexPoolFactory;
    bytes private _builderSuffix;

    mapping(address borrower => mapping(bytes32 marketId => CollateralConfig)) internal configs;

    error ZeroAddress();
    error UnknownIndexPool();
    error PoolNotReady();
    error InvalidSlippage();
    error InvalidBounty();
    error InvalidOverflowVault();
    error NotActive();
    error NotAuthorized();
    error NoGrowth();
    error BelowMinYield();
    error OracleSlippage(uint256 actual, uint256 minimum);
    error NothingConverted();
    error ZeroCollateral();
    error SwapRefused(address token);

    /// Largest refused swap leg, in 1e18 USD, handed back to the borrower instead of reverting.
    uint256 internal constant MAX_RETURNED_USD = 1e18;

    event CollateralRepayConfigured(
        address indexed borrower,
        bytes32 indexed marketId,
        address indexed indexPool,
        address overflowVault,
        uint256 baselineGrowthIndex
    );
    event CollateralRepayDisabled(address indexed borrower, bytes32 indexed marketId);
    event CollateralGrowthRepaid(
        address indexed borrower,
        bytes32 indexed marketId,
        address indexed keeper,
        uint256 yieldSharesWithdrawn,
        uint256 debtRepaid,
        uint256 overflowLent,
        uint256 keeperPaid
    );

    constructor(
        IMorpho morpho_,
        IIndexPoolFactory indexPoolFactory_,
        string memory builderCode_
    ) {
        if (address(morpho_) == address(0)) revert ZeroAddress();
        if (address(indexPoolFactory_) == address(0)) revert ZeroAddress();
        morpho = morpho_;
        indexPoolFactory = indexPoolFactory_;
        _builderSuffix = ERC8021Lib.encodeSuffix(builderCode_);
    }

    /// @notice Returns the ERC-8021 builder attribution suffix appended to Morpho repays and
    /// Longbow/Morpho overflow deposits (empty when disabled).
    function builderSuffix() external view returns (bytes memory) {
        return _builderSuffix;
    }

    /// @notice Enables automatic `growthIndex()` collateral harvesting for `msg.sender` on a
    /// Morpho Blue market whose collateral is an SZR `IndexPool`. Caller must also call
    /// `morpho.setAuthorization(address(this), true)`.
    function configure(
        IMorpho.MarketParams calldata marketParams,
        IHyperCoreOracle oracle,
        uint16 maxSlippageBps,
        uint16 keeperBountyBps,
        uint256 minYieldShares,
        address overflowVault
    ) external nonReentrant {
        if (!indexPoolFactory.isPool(marketParams.collateralToken)) {
            revert UnknownIndexPool();
        }
        if (address(oracle) == address(0)) revert ZeroAddress();
        if (maxSlippageBps > MAX_SLIPPAGE_BPS) revert InvalidSlippage();
        if (keeperBountyBps > MAX_BOUNTY_BPS) revert InvalidBounty();
        if (overflowVault != address(0)) {
            if (IMorphoVault(overflowVault).asset() != marketParams.loanToken) {
                revert InvalidOverflowVault();
            }
        }
        (bool ok, uint256 idx) = _safeReadGrowthIndex(marketParams.collateralToken);
        if (!ok) revert PoolNotReady();

        bytes32 id = keccak256(abi.encode(marketParams));
        (,, uint128 collateral) = morpho.position(id, msg.sender);
        if (collateral == 0) revert ZeroCollateral();
        // Re-configuring never moves the baseline backwards.
        uint256 previous = configs[msg.sender][id].lastGrowthIndex;
        if (previous > idx) idx = previous;
        configs[msg.sender][id] = CollateralConfig({
            active: true,
            oracle: oracle,
            overflowVault: overflowVault,
            maxSlippageBps: maxSlippageBps,
            keeperBountyBps: keeperBountyBps,
            minYieldShares: minYieldShares,
            lastGrowthIndex: idx,
            lastCollateral: collateral
        });
        emit CollateralRepayConfigured(
            msg.sender, id, marketParams.collateralToken, overflowVault, idx
        );
    }

    function disable(bytes32 marketId) external {
        configs[msg.sender][marketId].active = false;
        emit CollateralRepayDisabled(msg.sender, marketId);
    }

    function configOf(address borrower, bytes32 marketId)
        external
        view
        returns (CollateralConfig memory)
    {
        return configs[borrower][marketId];
    }

    /// @notice View helper returning currently harvestable collateral yield shares.
    function harvestableCollateralShares(
        address borrower,
        IMorpho.MarketParams calldata marketParams
    ) external view returns (uint256 yieldShares) {
        bytes32 id = keccak256(abi.encode(marketParams));
        CollateralConfig storage cfg = configs[borrower][id];
        if (!cfg.active) return 0;
        (,, uint128 collateral) = morpho.position(id, borrower);
        if (collateral == 0) return 0;
        (bool ok, uint256 current) = _safeReadGrowthIndex(marketParams.collateralToken);
        if (!ok) return 0;
        if (current <= cfg.lastGrowthIndex) return 0;
        return _yieldBase(collateral, cfg.lastCollateral)
            .fullMulDiv(current - cfg.lastGrowthIndex, current);
    }

    /// @notice Permissionless keeper entrypoint. Withdraws only `growthIndex()` excess collateral
    /// from `borrower`'s Morpho position, converts to `loanToken` under oracle bounds, repays
    /// debt, and deposits post-payoff surplus into `overflowVault` (or returns to `borrower`).
    function repayFromGrowth(address borrower, IMorpho.MarketParams calldata marketParams)
        external
        nonReentrant
        returns (uint256 yieldShares, uint256 debtRepaid, uint256 overflowLent)
    {
        bytes32 id = keccak256(abi.encode(marketParams));
        CollateralConfig storage cfg = configs[borrower][id];
        if (!cfg.active) revert NotActive();
        if (!morpho.isAuthorized(borrower, address(this))) revert NotAuthorized();

        (,, uint128 collateral) = morpho.position(id, borrower);
        (bool ok, uint256 current) = _safeReadGrowthIndex(marketParams.collateralToken);
        if (!ok) revert PoolNotReady();
        if (current <= cfg.lastGrowthIndex) revert NoGrowth();

        yieldShares = _yieldBase(collateral, cfg.lastCollateral)
            .fullMulDiv(current - cfg.lastGrowthIndex, current);
        if (yieldShares == 0) revert NoGrowth();
        if (yieldShares < cfg.minYieldShares) revert BelowMinYield();

        cfg.lastGrowthIndex = current;
        cfg.lastCollateral = uint256(collateral) - yieldShares;
        morpho.withdrawCollateral(marketParams, yieldShares, borrower, address(this));

        uint256 loanOut = _convertSharesToLoan(
            marketParams.collateralToken,
            marketParams.loanToken,
            yieldShares,
            borrower,
            cfg.oracle,
            cfg.maxSlippageBps
        );
        uint256 keeperPaid = loanOut * cfg.keeperBountyBps / 10_000;
        if (keeperPaid != 0) marketParams.loanToken.safeTransfer(msg.sender, keeperPaid);

        (debtRepaid, overflowLent) = _applyRepayAndOverflow(
            marketParams, borrower, cfg.overflowVault, loanOut - keeperPaid
        );

        emit CollateralGrowthRepaid(
            borrower, id, msg.sender, yieldShares, debtRepaid, overflowLent, keeperPaid
        );
    }

    function _yieldBase(uint256 collateral, uint256 lastCollateral)
        internal
        pure
        returns (uint256)
    {
        return collateral < lastCollateral ? collateral : lastCollateral;
    }

    function _convertSharesToLoan(
        address indexPool,
        address loanToken,
        uint256 yieldShares,
        address borrower,
        IHyperCoreOracle oracle,
        uint16 maxSlippageBps
    ) internal returns (uint256 loanOut) {
        address[] memory tokens = IIndexPool(indexPool).tokens();
        uint256[] memory exited = _exitExact(indexPool, tokens, yieldShares);

        uint256 swappedOut;
        uint256 swappedUsd;
        for (uint256 index; index < tokens.length; index++) {
            if (exited[index] == 0) continue;
            if (tokens[index] == loanToken) {
                loanOut += exited[index];
                continue;
            }
            (uint256 got, uint256 usd) =
                _swapLeg(indexPool, tokens[index], loanToken, exited[index], borrower, oracle);
            swappedOut += got;
            swappedUsd += usd;
        }
        loanOut += swappedOut;
        if (loanOut == 0) revert NothingConverted();

        // The floor covers swapped legs only; the in-kind loan leg would otherwise pad it.
        if (swappedUsd == 0) return loanOut;
        uint256 expected = swappedUsd.fullMulDiv(
            10 ** ICollateralToken(loanToken).decimals(), oracle.priceUsd(loanToken)
        );
        uint256 minimum = expected * (10_000 - maxSlippageBps) / 10_000;
        if (swappedOut < minimum) revert OracleSlippage(swappedOut, minimum);
    }

    /// @dev Swaps one exited leg into `loanToken`. A leg the pool refuses is still the
    /// borrower's, so it is handed back rather than left in this contract.
    function _swapLeg(
        address pool,
        address token,
        address loanToken,
        uint256 amount,
        address borrower,
        IHyperCoreOracle oracle
    ) internal returns (uint256 got, uint256 usd) {
        bool swapped;
        (swapped, got) = _trySwap(pool, token, loanToken, amount);
        usd = oracle.valueUsd(token, amount);
        if (!swapped) {
            // Collateral was already withdrawn for this leg; returning a real amount unswapped
            // would lower the position's health without repaying anything.
            if (usd >= MAX_RETURNED_USD) revert SwapRefused(token);
            token.safeTransfer(borrower, amount);
            return (0, 0);
        }
    }

    function _exitExact(address pool, address[] memory tokens, uint256 shares)
        internal
        returns (uint256[] memory exited)
    {
        uint256 count = tokens.length;
        uint256[] memory before = new uint256[](count);
        for (uint256 index; index < count; index++) {
            before[index] = tokens[index].balanceOf(address(this));
        }
        uint256[] memory minOut = new uint256[](count);
        address[] memory deferring = new address[](0);
        IIndexPool(pool).exit(shares, minOut, deferring, block.timestamp);
        exited = new uint256[](count);
        for (uint256 index; index < count; index++) {
            uint256 afterBal = tokens[index].balanceOf(address(this));
            if (afterBal > before[index]) exited[index] = afterBal - before[index];
        }
    }

    function _trySwap(address pool, address tokenIn, address tokenOut, uint256 amountIn)
        internal
        returns (bool swapped, uint256 amountOut)
    {
        try IIndexPool(pool).quoteSwap(tokenIn, tokenOut, amountIn, true) returns (
            uint256, uint256 quoted
        ) {
            if (quoted == 0) return (false, 0);
        } catch {
            return (false, 0);
        }
        tokenIn.safeApproveWithRetry(pool, amountIn);
        (, amountOut) = IIndexPool(pool)
            .swap(tokenIn, tokenOut, amountIn, true, 0, address(this), block.timestamp);
        tokenIn.safeApprove(pool, 0);
        return (true, amountOut);
    }

    function _applyRepayAndOverflow(
        IMorpho.MarketParams memory mp,
        address borrower,
        address overflowVault,
        uint256 available
    ) internal returns (uint256 debtRepaid, uint256 overflowLent) {
        morpho.accrueInterest(mp);
        bytes32 id = keccak256(abi.encode(mp));
        (, uint128 borrowShares,) = morpho.position(id, borrower);

        bytes memory suffix = _builderSuffix;
        if (borrowShares != 0) {
            (,, uint128 totalBorrowAssets, uint128 totalBorrowShares,,) = morpho.market(id);
            uint256 debtAssets = uint256(borrowShares)
                .fullMulDivUp(
                    uint256(totalBorrowAssets) + MORPHO_VIRTUAL_ASSETS,
                    uint256(totalBorrowShares) + MORPHO_VIRTUAL_SHARES
                );
            if (available >= debtAssets) {
                mp.loanToken.safeApproveWithRetry(address(morpho), debtAssets);
                (debtRepaid,) = ERC8021Lib.repayMorpho(
                    address(morpho), mp, 0, borrowShares, borrower, suffix
                );
                mp.loanToken.safeApprove(address(morpho), 0);
            } else {
                mp.loanToken.safeApproveWithRetry(address(morpho), available);
                (debtRepaid,) =
                    ERC8021Lib.repayMorpho(address(morpho), mp, available, 0, borrower, suffix);
                mp.loanToken.safeApprove(address(morpho), 0);
            }
        }

        uint256 surplus = available - debtRepaid;
        if (surplus == 0) return (debtRepaid, 0);

        if (overflowVault != address(0)) {
            mp.loanToken.safeApproveWithRetry(overflowVault, surplus);
            // Morpho Vault V2 (including Borro & Longbow vaults) may return 0 for `maxDeposit`,
            // so attempt `deposit` directly (with optional ERC-8021 suffix) and fall back cleanly.
            (bool deposited,) =
                ERC8021Lib.tryDepositVault(overflowVault, surplus, borrower, suffix);
            mp.loanToken.safeApprove(overflowVault, 0);
            if (deposited) return (debtRepaid, surplus);
        }
        mp.loanToken.safeTransfer(borrower, surplus);
        return (debtRepaid, 0);
    }

    function _safeReadGrowthIndex(address pool) internal view returns (bool ok, uint256 idx) {
        uint256 supply;
        try IIndexPool(pool).totalSupply() returns (uint256 s) {
            supply = s;
        } catch {
            return (false, 0);
        }
        if (supply < MIN_POOL_SUPPLY) return (false, 0);
        try IIndexPool(pool).growthIndex() returns (uint256 value) {
            if (value == 0) return (false, 0);
            return (true, value);
        } catch {
            return (false, 0);
        }
    }
}
