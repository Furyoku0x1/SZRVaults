// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { CoreWriterLib } from "../elysium/CoreWriterLib.sol";
import { HyperCorePrecompiles } from "../elysium/HyperCorePrecompiles.sol";
import { IHyperCoreOracle } from "../interfaces/IHyperCoreOracle.sol";
import { BaseAccumulationStrategy, IStrategyToken } from "./BaseAccumulationStrategy.sol";

/// @notice Asynchronous Elysium / HyperCore precompile accumulation strategy.
/// @dev Converts harvested `IndexPool` yield into `fundingToken` (bounded by HyperCore read
/// precompiles), bridges it to HyperCore via `coreBridgeTarget`, and dispatches a `CoreWriter`
/// action (`SPOT_ORDER`, `VAULT_DEPOSIT`, or `STAKING_DELEGATE`). Because HyperCore writes settle
/// asynchronously, this strategy is itself an ERC-20 receipt token representing pro-rata ownership
/// of its HyperCore position (valued live via read precompiles), minted immediately to the vault
/// on each harvest so depositors stream and claim their exact share without waiting for round-trip
/// settlement.
contract CoreWriterAccumulationStrategy is BaseAccumulationStrategy, ERC20 {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    enum CoreMode {
        SPOT_ORDER,
        VAULT_DEPOSIT,
        STAKING_DELEGATE
    }

    struct CoreConfig {
        string receiptName;
        string receiptSymbol;
        address indexPool;
        IHyperCoreOracle oracle;
        uint16 maxSlippageBps;
        address curator;
        address fundingToken;
        address settlementToken;
        address coreBridgeTarget;
        CoreMode mode;
        uint32 coreOrderAsset;
        uint64 coreQuoteToken;
        uint64 coreTargetToken;
        address targetAssetEvm;
        address coreVault;
        address coreValidator;
        uint16 maxOrderPremiumBps;
        address coreWriter;
        address spotBalanceTarget;
        address vaultEquityTarget;
        address delegatorSummaryTarget;
        address l1BlockTarget;
    }

    uint16 public constant MAX_PREMIUM_BPS = 1_000;
    uint256 internal constant CORE_PRICE_SCALE = 1e8;
    uint256 internal constant CORE_WEI_SCALE = 1e8;
    uint256 internal constant CORE_USD_SCALE = 1e6;

    string internal tokenName;
    string internal tokenSymbol;

    address public immutable fundingToken;
    uint8 public immutable fundingDecimals;
    address public immutable settlementToken;
    address public immutable coreBridgeTarget;
    CoreMode public immutable mode;

    uint32 public immutable coreOrderAsset;
    uint64 public immutable coreQuoteToken;
    uint64 public immutable coreTargetToken;
    address public immutable targetAssetEvm;
    address public immutable coreVault;
    address public immutable coreValidator;
    uint16 public immutable maxOrderPremiumBps;

    address public curator;
    address public nominee;
    bool public nativeLocked;

    address public coreWriter;
    address public spotBalanceTarget;
    address public vaultEquityTarget;
    address public delegatorSummaryTarget;
    address public l1BlockTarget;

    uint64 public lastCommitL1Block;
    uint256 public pendingInFlightUsd;
    uint128 public nextCloid;

    error NotCurator();
    error InvalidModeConfig();
    error InvalidPremium();
    error AlreadyNative();
    error AmountOverflow();
    error NothingToRetry();
    error NothingToRedeem();
    error UnsupportedMode();

    event CuratorNominated(address indexed next);
    event CuratorSet(address indexed next);
    event SwitchedToNative();
    event CoreHarvestDispatched(
        uint256 yieldShares,
        uint256 fundingAmount,
        uint256 fundedUsd,
        uint256 receiptsMinted,
        uint128 cloid
    );
    event SpotOrderRetried(uint64 limitPx, uint64 sz, uint128 cloid);
    event CoreWithdrawRequested(CoreMode mode, uint64 amount);
    event ReceiptsRedeemed(
        address indexed holder, address indexed receiver, uint256 receipts, uint256 paid
    );

    constructor(CoreConfig memory cfg)
        BaseAccumulationStrategy(cfg.indexPool, cfg.oracle, cfg.maxSlippageBps)
    {
        if (cfg.curator == address(0)) revert ZeroAddress();
        if (cfg.fundingToken == address(0)) revert ZeroAddress();
        if (cfg.settlementToken == address(0)) revert ZeroAddress();
        if (cfg.coreBridgeTarget == address(0)) revert ZeroAddress();
        if (cfg.maxOrderPremiumBps > MAX_PREMIUM_BPS) revert InvalidPremium();
        _validateMode(cfg);

        tokenName = cfg.receiptName;
        tokenSymbol = cfg.receiptSymbol;
        curator = cfg.curator;
        fundingToken = cfg.fundingToken;
        fundingDecimals = IStrategyToken(cfg.fundingToken).decimals();
        settlementToken = cfg.settlementToken;
        coreBridgeTarget = cfg.coreBridgeTarget;
        mode = cfg.mode;
        coreOrderAsset = cfg.coreOrderAsset;
        coreQuoteToken = cfg.coreQuoteToken;
        coreTargetToken = cfg.coreTargetToken;
        targetAssetEvm = cfg.targetAssetEvm;
        coreVault = cfg.coreVault;
        coreValidator = cfg.coreValidator;
        maxOrderPremiumBps = cfg.maxOrderPremiumBps;

        coreWriter = cfg.coreWriter == address(0) ? CoreWriterLib.CORE_WRITER : cfg.coreWriter;
        spotBalanceTarget = cfg.spotBalanceTarget == address(0)
            ? HyperCorePrecompiles.SPOT_BALANCE
            : cfg.spotBalanceTarget;
        vaultEquityTarget = cfg.vaultEquityTarget == address(0)
            ? HyperCorePrecompiles.VAULT_EQUITY
            : cfg.vaultEquityTarget;
        delegatorSummaryTarget = cfg.delegatorSummaryTarget == address(0)
            ? HyperCorePrecompiles.DELEGATOR_SUMMARY
            : cfg.delegatorSummaryTarget;
        l1BlockTarget = cfg.l1BlockTarget == address(0)
            ? HyperCorePrecompiles.L1_BLOCK_NUMBER
            : cfg.l1BlockTarget;
    }

    modifier onlyCurator() {
        if (msg.sender != curator) revert NotCurator();
        _;
    }

    function name() public view override returns (string memory) {
        return tokenName;
    }

    function symbol() public view override returns (string memory) {
        return tokenSymbol;
    }

    function outputToken() external view returns (address) {
        return address(this);
    }

    function nominateCurator(address next) external onlyCurator {
        nominee = next;
        emit CuratorNominated(next);
    }

    function acceptCurator() external {
        if (msg.sender != nominee) revert NotCurator();
        curator = msg.sender;
        nominee = address(0);
        emit CuratorSet(msg.sender);
    }

    /// @notice One-way switch locking all HyperCore precompile/CoreWriter addresses to native.
    function switchToNative() external onlyCurator {
        if (nativeLocked) revert AlreadyNative();
        nativeLocked = true;
        coreWriter = CoreWriterLib.CORE_WRITER;
        spotBalanceTarget = HyperCorePrecompiles.SPOT_BALANCE;
        vaultEquityTarget = HyperCorePrecompiles.VAULT_EQUITY;
        delegatorSummaryTarget = HyperCorePrecompiles.DELEGATOR_SUMMARY;
        l1BlockTarget = HyperCorePrecompiles.L1_BLOCK_NUMBER;
        emit SwitchedToNative();
    }

    /// @notice Converts harvested `IndexPool` shares into `fundingToken`, bridges to HyperCore,
    /// dispatches the configured `CoreWriter` action, and mints pro-rata receipt tokens to `vault`.
    function executeHarvest(uint256 yieldShares, bytes calldata)
        external
        nonReentrant
        onlyVault
        returns (uint256 receipts)
    {
        if (yieldShares == 0) revert ZeroAmount();
        (address[] memory tokens,) = _exitIndexPool(yieldShares);
        (uint256 fundingAmount, uint256 convertedUsd) =
            _swapBasketOnPool(indexPool, tokens, fundingToken);
        _enforceOracleFloor(convertedUsd, fundingToken, fundingAmount);

        uint256 fundedUsd = oracle.valueUsd(fundingToken, fundingAmount);
        uint256 preUsd = _effectiveCoreUsd();
        uint256 supply = totalSupply();
        if (supply == 0) {
            receipts = fundedUsd;
        } else if (preUsd == 0) {
            receipts = fundedUsd;
        } else {
            receipts = fundedUsd.fullMulDiv(supply, preUsd);
        }
        if (receipts == 0) revert ZeroAmount();

        _recordInFlight(fundedUsd);
        fundingToken.safeTransfer(coreBridgeTarget, fundingAmount);
        uint128 cloid = _dispatchCoreAction(fundingAmount);

        _mint(vault, receipts);
        emit CoreHarvestDispatched(yieldShares, fundingAmount, fundedUsd, receipts, cloid);
    }

    /// @notice Permissionless retry for `SPOT_ORDER` mode if an earlier IOC order left unfilled
    /// quote balance on HyperCore.
    function retrySpotOrder() external nonReentrant returns (uint64 limitPx, uint64 sz) {
        if (mode != CoreMode.SPOT_ORDER) revert UnsupportedMode();
        HyperCorePrecompiles.SpotBalance memory quoteBal =
            HyperCorePrecompiles.spotBalance(spotBalanceTarget, address(this), coreQuoteToken);
        if (quoteBal.total <= quoteBal.hold) revert NothingToRetry();
        uint64 freeQuote = quoteBal.total - quoteBal.hold;
        uint256 quoteUsd =
            uint256(freeQuote).fullMulDiv(oracle.priceUsd(fundingToken), CORE_WEI_SCALE);
        (limitPx, sz) = _quoteSpotOrder(quoteUsd);
        if (sz == 0) revert NothingToRetry();
        uint128 cloid = ++nextCloid;
        CoreWriterLib.send(
            coreWriter,
            CoreWriterLib.encodeLimitOrder(
                coreOrderAsset, true, limitPx, sz, false, CoreWriterLib.TIF_IOC, cloid
            )
        );
        emit SpotOrderRetried(limitPx, sz, cloid);
    }

    /// @notice Curator-triggered HyperCore unwind to bridge settled tokens back to EVM for receipt
    /// redemptions (`spotSend` for spot, `vaultTransfer(false)` for vault, `stakingWithdraw` for
    /// staking).
    function requestCoreWithdraw(uint64 amount, address destination)
        external
        nonReentrant
        onlyCurator
    {
        if (amount == 0) revert ZeroAmount();
        if (mode == CoreMode.SPOT_ORDER) {
            address dest = destination == address(0) ? coreBridgeTarget : destination;
            CoreWriterLib.send(
                coreWriter, CoreWriterLib.encodeSpotSend(dest, coreTargetToken, amount)
            );
        } else if (mode == CoreMode.VAULT_DEPOSIT) {
            CoreWriterLib.send(
                coreWriter, CoreWriterLib.encodeVaultTransfer(coreVault, false, amount)
            );
        } else {
            CoreWriterLib.send(coreWriter, CoreWriterLib.encodeStakingWithdraw(amount));
        }
        emit CoreWithdrawRequested(mode, amount);
    }

    /// @notice Burns receipt tokens for a pro-rata share of settled `settlementToken` on EVM.
    function redeemReceipts(uint256 receiptAmount, address receiver)
        external
        nonReentrant
        returns (uint256 paid)
    {
        if (receiver == address(0)) revert ZeroAddress();
        if (receiptAmount == 0) revert ZeroAmount();
        uint256 supply = totalSupply();
        uint256 available = settlementToken.balanceOf(address(this));
        if (available == 0) revert NothingToRedeem();
        paid = receiptAmount.fullMulDiv(available, supply);
        if (paid == 0) revert NothingToRedeem();
        _burn(msg.sender, receiptAmount);
        settlementToken.safeTransfer(receiver, paid);
        emit ReceiptsRedeemed(msg.sender, receiver, receiptAmount, paid);
    }

    /// @notice Total HyperCore position USD value (18-decimal WAD) read live via precompiles.
    function liveCoreValueUsd() public view returns (uint256) {
        if (mode == CoreMode.SPOT_ORDER) {
            HyperCorePrecompiles.SpotBalance memory quoteBal = HyperCorePrecompiles.spotBalance(
                spotBalanceTarget, address(this), coreQuoteToken
            );
            HyperCorePrecompiles.SpotBalance memory targetBal = HyperCorePrecompiles.spotBalance(
                spotBalanceTarget, address(this), coreTargetToken
            );
            uint256 qUsd = uint256(quoteBal.total)
                .fullMulDiv(oracle.priceUsd(fundingToken), CORE_WEI_SCALE);
            uint256 tUsd = uint256(targetBal.total)
                .fullMulDiv(oracle.priceUsd(targetAssetEvm), CORE_WEI_SCALE);
            return qUsd + tUsd;
        }
        if (mode == CoreMode.VAULT_DEPOSIT) {
            HyperCorePrecompiles.UserVaultEquity memory eq =
                HyperCorePrecompiles.vaultEquity(vaultEquityTarget, address(this), coreVault);
            return uint256(eq.equity) * 1e12;
        }
        HyperCorePrecompiles.DelegatorSummary memory summary =
            HyperCorePrecompiles.delegatorSummary(delegatorSummaryTarget, address(this));
        uint256 totalWei = uint256(summary.delegated) + uint256(summary.undelegated)
            + uint256(summary.totalPendingWithdrawal);
        return totalWei.fullMulDiv(oracle.priceUsd(fundingToken), CORE_WEI_SCALE);
    }

    function _effectiveCoreUsd() internal view returns (uint256) {
        uint256 live = liveCoreValueUsd();
        uint64 l1Block = HyperCorePrecompiles.l1BlockNumber(l1BlockTarget);
        if (l1Block == lastCommitL1Block) return live + pendingInFlightUsd;
        return live;
    }

    function _recordInFlight(uint256 fundedUsd) internal {
        uint64 l1Block = HyperCorePrecompiles.l1BlockNumber(l1BlockTarget);
        if (l1Block > lastCommitL1Block) {
            lastCommitL1Block = l1Block;
            pendingInFlightUsd = fundedUsd;
        } else {
            pendingInFlightUsd += fundedUsd;
        }
    }

    function _dispatchCoreAction(uint256 fundingAmount) internal returns (uint128 cloid) {
        if (mode == CoreMode.SPOT_ORDER) {
            uint256 fundedUsd = oracle.valueUsd(fundingToken, fundingAmount);
            (uint64 limitPx, uint64 sz) = _quoteSpotOrder(fundedUsd);
            if (sz == 0) return 0;
            cloid = ++nextCloid;
            CoreWriterLib.send(
                coreWriter,
                CoreWriterLib.encodeLimitOrder(
                    coreOrderAsset, true, limitPx, sz, false, CoreWriterLib.TIF_IOC, cloid
                )
            );
            return cloid;
        }
        if (mode == CoreMode.VAULT_DEPOSIT) {
            uint64 usd6 = _toCoreScaled(fundingAmount, fundingDecimals, 6);
            CoreWriterLib.send(
                coreWriter, CoreWriterLib.encodeVaultTransfer(coreVault, true, usd6)
            );
            return 0;
        }
        uint64 amountWei = _toCoreScaled(fundingAmount, fundingDecimals, 8);
        CoreWriterLib.send(coreWriter, CoreWriterLib.encodeStakingDeposit(amountWei));
        CoreWriterLib.send(
            coreWriter, CoreWriterLib.encodeTokenDelegate(coreValidator, amountWei, false)
        );
        return 0;
    }

    function _quoteSpotOrder(uint256 quoteUsdWad)
        internal
        view
        returns (uint64 limitPx, uint64 sz)
    {
        uint256 targetPxWad = oracle.priceUsd(targetAssetEvm);
        uint256 limitPxWad = targetPxWad * (10_000 + maxOrderPremiumBps) / 10_000;
        uint256 rawPx = limitPxWad.fullMulDiv(CORE_PRICE_SCALE, 1e18);
        uint256 rawSz = quoteUsdWad.fullMulDiv(CORE_WEI_SCALE, limitPxWad);
        if (rawPx > type(uint64).max) revert AmountOverflow();
        if (rawSz > type(uint64).max) revert AmountOverflow();
        limitPx = uint64(rawPx);
        sz = uint64(rawSz);
    }

    function _toCoreScaled(uint256 amount, uint8 fromDecimals, uint8 toDecimals)
        internal
        pure
        returns (uint64)
    {
        uint256 scaled;
        if (fromDecimals >= toDecimals) {
            scaled = amount / (10 ** (fromDecimals - toDecimals));
        } else {
            scaled = amount * (10 ** (toDecimals - fromDecimals));
        }
        if (scaled > type(uint64).max) revert AmountOverflow();
        return uint64(scaled);
    }

    function _validateMode(CoreConfig memory cfg) internal pure {
        if (cfg.mode == CoreMode.SPOT_ORDER) {
            if (cfg.targetAssetEvm == address(0)) revert InvalidModeConfig();
            return;
        }
        if (cfg.mode == CoreMode.VAULT_DEPOSIT) {
            if (cfg.coreVault == address(0)) revert InvalidModeConfig();
            return;
        }
        if (cfg.coreValidator == address(0)) revert InvalidModeConfig();
    }
}
