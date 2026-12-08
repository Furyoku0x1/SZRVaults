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
interface IWrappedNative {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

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
        address withdrawableTarget;
        /// System address `settlementCoreToken` is sent to when bridging back to the EVM.
        /// Zero means `coreBridgeTarget`.
        address coreSettlementBridge;
        uint8 coreQuoteWeiDecimals;
        uint8 coreTargetWeiDecimals;
        uint8 targetSzDecimals;
        /// L1 blocks a bridged amount is still counted as in flight. CoreWriter orders and
        /// vault transfers settle a few seconds after the EVM block; tune per chain.
        uint64 inFlightL1Blocks;
        /// True when `fundingToken` is the wrapped native token, which bridges as native value.
        bool fundingIsWrappedNative;
    }

    uint16 public constant MAX_PREMIUM_BPS = 1_000;
    uint256 internal constant CORE_PRICE_SCALE = 1e8;
    uint256 internal constant CORE_SZ_SCALE = 1e8;
    uint8 internal constant SPOT_MAX_DECIMALS = 8;
    uint8 internal constant MAX_WEI_DECIMALS = 18;
    uint64 internal constant MAX_IN_FLIGHT_BLOCKS = 100;
    uint8 internal constant STAKING_WEI_DECIMALS = 8;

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
    address public immutable coreSettlementBridge;
    uint64 public immutable settlementCoreToken;
    uint256 internal immutable quoteWeiScale;
    uint256 internal immutable targetWeiScale;
    /// EVM units of `fundingToken` per HyperCore wei; bridged amounts are multiples of this.
    uint256 internal immutable fundingBridgeUnit;
    uint8 public immutable targetSzDecimals;
    uint64 public immutable inFlightL1Blocks;
    bool public immutable fundingIsWrappedNative;

    address public curator;
    address public nominee;
    bool public nativeLocked;

    address public coreWriter;
    address public spotBalanceTarget;
    address public vaultEquityTarget;
    address public delegatorSummaryTarget;
    address public l1BlockTarget;
    address public withdrawableTarget;

    uint64 public lastCommitL1Block;
    uint256 public inFlightFloorUsd;
    uint128 public nextCloid;
    uint64 public lastOrderL1Block;

    error NotCurator();
    error InvalidModeConfig();
    error InvalidPremium();
    error AlreadyNative();
    error AmountOverflow();
    error NothingToRetry();
    error NothingToRedeem();
    error UnsupportedMode();
    error InsufficientSettlement(uint256 owed, uint256 available);
    error OrderInFlight();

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
    event CoreWithdrawFinalized(CoreMode mode, uint64 amount);
    event BridgedToEvm(uint64 coreToken, uint64 weiAmount);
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
        if (cfg.coreQuoteWeiDecimals > MAX_WEI_DECIMALS) revert InvalidModeConfig();
        if (cfg.coreTargetWeiDecimals > MAX_WEI_DECIMALS) revert InvalidModeConfig();
        if (cfg.targetSzDecimals > SPOT_MAX_DECIMALS) revert InvalidModeConfig();
        if (cfg.inFlightL1Blocks > MAX_IN_FLIGHT_BLOCKS) revert InvalidModeConfig();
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
        coreSettlementBridge = cfg.coreSettlementBridge == address(0)
            ? cfg.coreBridgeTarget
            : cfg.coreSettlementBridge;
        settlementCoreToken =
            cfg.mode == CoreMode.SPOT_ORDER ? cfg.coreTargetToken : cfg.coreQuoteToken;
        quoteWeiScale = 10 ** cfg.coreQuoteWeiDecimals;
        targetWeiScale = 10 ** cfg.coreTargetWeiDecimals;
        uint8 fundingDec = IStrategyToken(cfg.fundingToken).decimals();
        fundingBridgeUnit = fundingDec > cfg.coreQuoteWeiDecimals
            ? 10 ** (fundingDec - cfg.coreQuoteWeiDecimals)
            : 1;
        targetSzDecimals = cfg.targetSzDecimals;
        inFlightL1Blocks = cfg.inFlightL1Blocks;
        fundingIsWrappedNative = cfg.fundingIsWrappedNative;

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
        withdrawableTarget = cfg.withdrawableTarget == address(0)
            ? HyperCorePrecompiles.WITHDRAWABLE
            : cfg.withdrawableTarget;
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

    /// @notice Accepts native value from unwrapping and from HyperCore bridging back.
    receive() external payable { }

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
        withdrawableTarget = HyperCorePrecompiles.WITHDRAWABLE;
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
        // Value existing receipts before this harvest's tokens touch the strategy's balances.
        uint256 preUsd = _effectiveCoreUsd();
        (address[] memory tokens, uint256[] memory received) = _exitIndexPool(yieldShares);
        (uint256 fundingAmount, uint256 swappedOut, uint256 swappedUsd) =
            _swapBasketOnPool(indexPool, tokens, received, fundingToken);
        _enforceSwapFloor(swappedUsd, fundingToken, swappedOut);
        // HyperCore credits whole wei only; anything finer would be lost in the bridge.
        fundingAmount -= fundingAmount % fundingBridgeUnit;
        if (fundingAmount == 0) revert NothingConverted();

        uint256 fundedUsd = oracle.valueUsd(fundingToken, fundingAmount);
        uint256 supply = totalSupply();
        if (supply == 0) {
            receipts = fundedUsd;
        } else if (preUsd == 0) {
            receipts = fundedUsd;
        } else {
            receipts = fundedUsd.fullMulDiv(supply, preUsd);
        }
        if (receipts == 0) revert ZeroAmount();

        // Until HyperCore credits the bridge the precompiles under-report. Harvests and
        // redemptions wait while the value reads below what was there plus what was sent.
        // Fees, spread and small price moves mean the settled value lands a little under
        // the sum; allow the same tolerance the swaps are held to.
        inFlightFloorUsd = (preUsd + fundedUsd) * (10_000 - maxSlippageBps) / 10_000;
        lastCommitL1Block = HyperCorePrecompiles.l1BlockNumber(l1BlockTarget);
        _bridgeFunding(fundingAmount);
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
        // One order per settlement window: an earlier order may still be queued on HyperCore.
        uint64 l1Block = HyperCorePrecompiles.l1BlockNumber(l1BlockTarget);
        // The curator may override, so harvests landing every window cannot block retries.
        if (msg.sender != curator) {
            if (lastOrderL1Block != 0) {
                if (l1Block <= lastOrderL1Block + inFlightL1Blocks) revert OrderInFlight();
            }
        }
        lastOrderL1Block = l1Block;
        uint64 freeQuote = quoteBal.total - quoteBal.hold;
        uint256 quoteUsd =
            uint256(freeQuote).fullMulDiv(oracle.priceUsd(fundingToken), quoteWeiScale);
        (limitPx, sz) = _quoteSpotOrder(quoteUsd);
        if (limitPx == 0) revert NothingToRetry();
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

    /// @notice Unwind step 1 (curator): `vaultTransfer` withdrawal in vault mode, undelegate in
    /// staking mode. Spot mode has nothing to unwind before bridging.
    function requestCoreWithdraw(uint64 amount) external nonReentrant onlyCurator {
        if (amount == 0) revert ZeroAmount();
        if (mode == CoreMode.VAULT_DEPOSIT) {
            CoreWriterLib.send(
                coreWriter, CoreWriterLib.encodeVaultTransfer(coreVault, false, amount)
            );
        } else if (mode == CoreMode.STAKING_DELEGATE) {
            CoreWriterLib.send(
                coreWriter, CoreWriterLib.encodeTokenDelegate(coreValidator, amount, true)
            );
        } else {
            revert UnsupportedMode();
        }
        emit CoreWithdrawRequested(mode, amount);
    }

    /// @notice Unwind step 2 (curator), once step 1 has settled on HyperCore: perp to spot
    /// class transfer in vault mode, staking withdrawal in staking mode.
    function finalizeCoreWithdraw(uint64 amount) external nonReentrant onlyCurator {
        if (amount == 0) revert ZeroAmount();
        if (mode == CoreMode.VAULT_DEPOSIT) {
            CoreWriterLib.send(coreWriter, CoreWriterLib.encodeUsdClassTransfer(amount, false));
        } else if (mode == CoreMode.STAKING_DELEGATE) {
            CoreWriterLib.send(coreWriter, CoreWriterLib.encodeStakingWithdraw(amount));
        } else {
            revert UnsupportedMode();
        }
        emit CoreWithdrawFinalized(mode, amount);
    }

    /// @notice Final unwind step (curator): sends HyperCore spot `settlementCoreToken` to its
    /// bridge address, which credits this contract on the EVM for `redeemReceipts`.
    /// @dev The destination is fixed, so the curator cannot move the position elsewhere.
    function bridgeToEvm(uint64 weiAmount) external nonReentrant onlyCurator {
        if (weiAmount == 0) revert ZeroAmount();
        CoreWriterLib.send(
            coreWriter,
            CoreWriterLib.encodeSpotSend(coreSettlementBridge, settlementCoreToken, weiAmount)
        );
        emit BridgedToEvm(settlementCoreToken, weiAmount);
    }

    /// @notice Burns receipt tokens for their full pro-rata value, paid in `settlementToken`.
    /// @dev A receipt is a claim on the whole position (HyperCore plus what has bridged back),
    /// so the payout is that share valued by the oracle. Reverts when less than that has
    /// bridged back so far, so a holder is never paid a fraction for a full burn.
    function redeemReceipts(uint256 receiptAmount, address receiver)
        external
        nonReentrant
        returns (uint256 paid)
    {
        if (receiver == address(0)) revert ZeroAddress();
        if (receiptAmount == 0) revert ZeroAmount();
        _wrapNative();
        uint256 owedUsd = receiptAmount.fullMulDiv(_effectiveCoreUsd(), totalSupply());
        paid = _minOutputFromUsd(owedUsd, settlementToken, 0);
        if (paid == 0) revert NothingToRedeem();
        uint256 available = _settlementBalance();
        if (paid > available) revert InsufficientSettlement(paid, available);
        // Value leaving must leave the in-flight floor too, or later readers are overvalued.
        inFlightFloorUsd = inFlightFloorUsd > owedUsd ? inFlightFloorUsd - owedUsd : 0;
        _burn(msg.sender, receiptAmount);
        settlementToken.safeTransfer(receiver, paid);
        emit ReceiptsRedeemed(msg.sender, receiver, receiptAmount, paid);
    }

    /// @notice Total HyperCore position USD value (18-decimal WAD) read live via precompiles.
    function liveCoreValueUsd() public view returns (uint256) {
        // Spot quote balance counts in every mode: it is where bridged funding lands and
        // where unwound funds wait before bridging back.
        HyperCorePrecompiles.SpotBalance memory quoteBal =
            HyperCorePrecompiles.spotBalance(spotBalanceTarget, address(this), coreQuoteToken);
        uint256 usd =
            uint256(quoteBal.total).fullMulDiv(oracle.priceUsd(fundingToken), quoteWeiScale);
        if (mode == CoreMode.SPOT_ORDER) {
            HyperCorePrecompiles.SpotBalance memory targetBal = HyperCorePrecompiles.spotBalance(
                spotBalanceTarget, address(this), coreTargetToken
            );
            return usd
                + uint256(targetBal.total)
                    .fullMulDiv(oracle.priceUsd(targetAssetEvm), targetWeiScale);
        }
        if (mode == CoreMode.VAULT_DEPOSIT) {
            // Perp-class USDC counts too: funds pass through it on the way into the vault
            // and again on the way out, before `finalizeCoreWithdraw` moves them to spot.
            HyperCorePrecompiles.UserVaultEquity memory eq =
                HyperCorePrecompiles.vaultEquity(vaultEquityTarget, address(this), coreVault);
            uint256 perpUsd6 =
                HyperCorePrecompiles.withdrawable(withdrawableTarget, address(this));
            return usd + (uint256(eq.equity) + perpUsd6) * 1e12;
        }
        HyperCorePrecompiles.DelegatorSummary memory summary =
            HyperCorePrecompiles.delegatorSummary(delegatorSummaryTarget, address(this));
        uint256 totalWei = uint256(summary.delegated) + uint256(summary.undelegated)
            + uint256(summary.totalPendingWithdrawal);
        return usd + totalWei.fullMulDiv(oracle.priceUsd(fundingToken), quoteWeiScale);
    }

    /// @dev Everything receipts are a claim on: the HyperCore position, funding still in
    /// flight, and settlement tokens already bridged back to the EVM.
    function _effectiveCoreUsd() internal view returns (uint256 usd) {
        usd = liveCoreValueUsd();
        uint256 settled = _settlementBalance();
        if (fundingIsWrappedNative) settled += address(this).balance;
        if (settled != 0) usd += oracle.valueUsd(settlementToken, settled);
        if (usd >= inFlightFloorUsd) return usd;
        // Below the floor inside the window means the last bridge has not been credited yet
        // (or prices just moved). Either way there is no fair value to mint or redeem at, so
        // wait; the window is a few L1 blocks and cannot be extended.
        uint256 l1Block = HyperCorePrecompiles.l1BlockNumber(l1BlockTarget);
        if (l1Block <= uint256(lastCommitL1Block) + inFlightL1Blocks) revert OrderInFlight();
    }

    /// @dev Settlement tokens held for receipt holders. Basket tokens waiting for a retried
    /// swap (`carried`) belong to the next harvest, not to redemptions.
    function _settlementBalance() internal view returns (uint256) {
        return settlementToken.balanceOf(address(this)) - carried[settlementToken];
    }

    /// @dev Sends funding to HyperCore from this contract, so the credit lands on this
    /// contract's HyperCore account. Wrapped native is unwrapped and sent as value.
    function _bridgeFunding(uint256 fundingAmount) internal {
        if (fundingIsWrappedNative) {
            IWrappedNative(fundingToken).withdraw(fundingAmount);
            SafeTransferLib.safeTransferETH(coreBridgeTarget, fundingAmount);
            return;
        }
        fundingToken.safeTransfer(coreBridgeTarget, fundingAmount);
    }

    /// @dev Native value bridged back from HyperCore is wrapped so it can be paid out.
    function _wrapNative() internal {
        if (!fundingIsWrappedNative) return;
        uint256 held = address(this).balance;
        if (held != 0) IWrappedNative(fundingToken).deposit{ value: held }();
    }

    function _dispatchCoreAction(uint256 fundingAmount) internal returns (uint128 cloid) {
        if (mode == CoreMode.SPOT_ORDER) {
            uint256 fundedUsd = oracle.valueUsd(fundingToken, fundingAmount);
            (uint64 limitPx, uint64 sz) = _quoteSpotOrder(fundedUsd);
            if (sz == 0) return 0;
            if (limitPx == 0) return 0;
            lastOrderL1Block = HyperCorePrecompiles.l1BlockNumber(l1BlockTarget);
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
            if (usd6 == 0) revert ZeroAmount();
            // Bridged USDC lands in the spot class; vault deposits draw on the perp class.
            CoreWriterLib.send(coreWriter, CoreWriterLib.encodeUsdClassTransfer(usd6, true));
            CoreWriterLib.send(
                coreWriter, CoreWriterLib.encodeVaultTransfer(coreVault, true, usd6)
            );
            return 0;
        }
        uint64 amountWei = _toCoreScaled(fundingAmount, fundingDecimals, 8);
        if (amountWei == 0) revert ZeroAmount();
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
        uint256 rawSz = quoteUsdWad.fullMulDiv(CORE_SZ_SCALE, limitPxWad);
        // HyperCore silently drops orders that break its tick and lot rules. The buy price is
        // rounded down so the premium cap is never exceeded.
        rawPx = CoreWriterLib.quantizePx(rawPx, targetSzDecimals, SPOT_MAX_DECIMALS, false);
        rawSz = CoreWriterLib.quantizeSz(rawSz, targetSzDecimals);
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
        // Native value is priced and paid out as `settlementToken`, which only holds when
        // the wrapped native token is both what is staked and what is redeemed.
        if (cfg.fundingIsWrappedNative) {
            if (cfg.mode != CoreMode.STAKING_DELEGATE) revert InvalidModeConfig();
            if (cfg.settlementToken != cfg.fundingToken) revert InvalidModeConfig();
        }
        if (cfg.mode == CoreMode.SPOT_ORDER) {
            if (cfg.targetAssetEvm == address(0)) revert InvalidModeConfig();
            return;
        }
        if (cfg.mode == CoreMode.VAULT_DEPOSIT) {
            if (cfg.coreVault == address(0)) revert InvalidModeConfig();
            return;
        }
        if (cfg.coreValidator == address(0)) revert InvalidModeConfig();
        // Staking amounts are sent in 8-decimal wei; the valuation must use the same scale.
        if (cfg.coreQuoteWeiDecimals != STAKING_WEI_DECIMALS) revert InvalidModeConfig();
    }
}
