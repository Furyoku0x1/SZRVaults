// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IIndexYieldVault } from "../interfaces/IIndexYieldVault.sol";
import { IMorpho, IMorphoVault } from "../interfaces/IMorpho.sol";
import { ERC8021Lib } from "./ERC8021Lib.sol";

interface IRepayerVaultFactory {
    function isVault(address vault) external view returns (bool);
}

/// @notice Non-custodial self-repaying router over `IndexYieldVault` shares for Morpho Blue and
/// Borro Markets loans, with automatic overflow into a Morpho/Borro ERC-4626 lending vault once
/// the loan is paid off.
/// @dev Supports vaults whose `outputToken` is either Morpho's `loanToken` directly (e.g. `USDG`
/// or `USDC`) or an ERC-4626 lending vault share over `loanToken` (e.g. Borro `bUSDG` from
/// `MorphoVaultLendingStrategy`), redeeming only the shares needed to cover live debt.
contract MorphoVaultRepayer is ReentrancyGuard {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    struct VaultPool {
        uint256 totalStaked;
        uint256 accRewardPerShare;
    }

    struct UserPosition {
        uint256 staked;
        uint256 paid;
        uint256 accrued;
        bool configured;
        bool rewardIsVaultShare;
        address borrower;
        address overflowVault;
        uint16 keeperBountyBps;
        IMorpho.MarketParams marketParams;
    }

    uint16 public constant MAX_BOUNTY_BPS = 500;
    uint256 internal constant ACC_SCALE = 1e36;
    uint256 internal constant MORPHO_VIRTUAL_SHARES = 1e6;
    uint256 internal constant MORPHO_VIRTUAL_ASSETS = 1;

    IMorpho public immutable morpho;
    IRepayerVaultFactory public immutable vaultFactory;
    bytes private _builderSuffix;

    mapping(address vault => VaultPool) public pools;
    mapping(address vault => mapping(address user => UserPosition)) internal positions;

    error ZeroAddress();
    error ZeroAmount();
    error UnknownVault();
    error InvalidBounty();
    error IncompatibleReward();
    error InvalidOverflowVault();
    error NotConfigured();
    error InsufficientStake();
    error NothingToRepay();
    error LendingVaultIlliquid();
    error RedeemedNothing();
    error TransferMismatch();

    event Configured(
        address indexed user,
        address indexed vault,
        bytes32 indexed marketId,
        address borrower,
        address overflowVault,
        uint16 keeperBountyBps
    );
    event Staked(address indexed user, address indexed vault, uint256 shares);
    event Unstaked(
        address indexed user, address indexed vault, uint256 shares, address receiver
    );
    event Repaid(
        address indexed user,
        address indexed vault,
        address indexed keeper,
        uint256 debtRepaid,
        uint256 overflowLent,
        uint256 surplusReturned,
        uint256 keeperPaid
    );

    constructor(
        IMorpho morpho_,
        IRepayerVaultFactory vaultFactory_,
        string memory builderCode_
    ) {
        if (address(morpho_) == address(0)) revert ZeroAddress();
        // Without a factory any contract could pose as a vault and report fake rewards.
        if (address(vaultFactory_) == address(0)) revert ZeroAddress();
        morpho = morpho_;
        vaultFactory = vaultFactory_;
        _builderSuffix = ERC8021Lib.encodeSuffix(builderCode_);
    }

    /// @notice Returns the ERC-8021 builder attribution suffix appended to Morpho repays and
    /// Longbow/Morpho overflow deposits (empty when disabled).
    function builderSuffix() external view returns (bytes memory) {
        return _builderSuffix;
    }

    /// @notice Configures the Morpho / Borro market to repay with accrued yield from `vault`, and
    /// an optional ERC-4626 `overflowVault` (e.g. `bUSDG`) that receives surplus once debt is 0.
    function configure(
        address vault,
        IMorpho.MarketParams calldata marketParams,
        address borrower,
        address overflowVault,
        uint16 keeperBountyBps
    ) external nonReentrant {
        _verifyVault(vault);
        if (marketParams.loanToken == address(0)) revert ZeroAddress();
        if (keeperBountyBps > MAX_BOUNTY_BPS) revert InvalidBounty();
        bool isShare = _checkRewardCompatibility(vault, marketParams.loanToken);
        if (overflowVault != address(0)) {
            if (IMorphoVault(overflowVault).asset() != marketParams.loanToken) {
                revert InvalidOverflowVault();
            }
        }
        UserPosition storage pos = positions[vault][msg.sender];
        pos.configured = true;
        pos.rewardIsVaultShare = isShare;
        pos.borrower = borrower == address(0) ? msg.sender : borrower;
        pos.overflowVault = overflowVault;
        pos.keeperBountyBps = keeperBountyBps;
        pos.marketParams = marketParams;

        emit Configured(
            msg.sender,
            vault,
            keccak256(abi.encode(marketParams)),
            pos.borrower,
            overflowVault,
            keeperBountyBps
        );
    }

    /// @notice Deposits `IndexYieldVault` shares so their yield automatically repays the caller's
    /// configured Morpho / Borro position. Principal shares remain withdrawable at any time.
    function stake(address vault, uint256 shares) external nonReentrant {
        _verifyVault(vault);
        if (shares == 0) revert ZeroAmount();
        UserPosition storage pos = positions[vault][msg.sender];
        if (!pos.configured) revert NotConfigured();

        _syncAndSettle(vault, msg.sender);
        _pullExact(vault, shares);
        pools[vault].totalStaked += shares;
        pos.staked += shares;
        emit Staked(msg.sender, vault, shares);
    }

    /// @notice Withdraws staked `IndexYieldVault` shares unconditionally (never blocked by Morpho).
    function unstake(address vault, uint256 shares, address receiver) external nonReentrant {
        if (receiver == address(0)) revert ZeroAddress();
        if (shares == 0) revert ZeroAmount();
        UserPosition storage pos = positions[vault][msg.sender];
        if (shares > pos.staked) revert InsufficientStake();

        _syncAndSettle(vault, msg.sender);
        pos.staked -= shares;
        pools[vault].totalStaked -= shares;
        vault.safeTransfer(receiver, shares);
        emit Unstaked(msg.sender, vault, shares, receiver);
    }

    /// @notice Withdraws unapplied accrued rewards directly without repaying Morpho.
    function withdrawAccrued(address vault, address receiver)
        external
        nonReentrant
        returns (uint256 amount)
    {
        if (receiver == address(0)) revert ZeroAddress();
        _syncAndSettle(vault, msg.sender);
        UserPosition storage pos = positions[vault][msg.sender];
        amount = pos.accrued;
        if (amount == 0) return 0;
        pos.accrued = 0;
        IIndexYieldVault(vault).outputToken().safeTransfer(receiver, amount);
    }

    /// @notice Permissionless keeper entrypoint. Claims accrued rewards for `user` from `vault`,
    /// repays their live Morpho/Borro/Longbow debt, and routes post-payoff surplus into
    /// `overflowVault` (or directly back to `user`).
    function repayFor(address vault, address user)
        external
        returns (uint256 debtRepaid, uint256 overflowLent, uint256 surplusReturned)
    {
        return repayFor(vault, user, type(uint256).max);
    }

    /// @notice Chunked keeper entrypoint for partial lending-vault liquidity. When the vault's
    /// `outputToken` is an ERC-4626 lending share (`lbcoreUSDG`, `bUSDG`, etc.) under high
    /// utilization, redeems at most `maxSharesToRedeem` (further clamped by `maxRedeem` when
    /// reported non-zero), pays keeper bounty only on shares actually processed, and leaves any
    /// remaining shares in `pos.accrued` earning lending yield until more liquidity frees up.
    function repayFor(address vault, address user, uint256 maxSharesToRedeem)
        public
        nonReentrant
        returns (uint256 debtRepaid, uint256 overflowLent, uint256 surplusReturned)
    {
        UserPosition storage pos = positions[vault][user];
        if (!pos.configured) revert NotConfigured();
        _syncAndSettle(vault, user);

        uint256 available = pos.accrued;
        if (available == 0) revert NothingToRepay();

        address rewardTok = IIndexYieldVault(vault).outputToken();
        uint256 keeperPaid;

        if (pos.rewardIsVaultShare) {
            (debtRepaid, surplusReturned, keeperPaid) =
                _repayFromVaultShares(pos, user, rewardTok, available, maxSharesToRedeem);
        } else {
            pos.accrued = 0;
            keeperPaid = available * pos.keeperBountyBps / 10_000;
            if (keeperPaid != 0) rewardTok.safeTransfer(msg.sender, keeperPaid);
            (debtRepaid, overflowLent, surplusReturned) =
                _repayAndOverflow(pos, user, available - keeperPaid);
        }

        emit Repaid(
            user, vault, msg.sender, debtRepaid, overflowLent, surplusReturned, keeperPaid
        );
    }

    function positionOf(address vault, address user)
        external
        view
        returns (UserPosition memory)
    {
        return positions[vault][user];
    }

    function pendingReward(address vault, address user) external view returns (uint256) {
        VaultPool storage pool = pools[vault];
        UserPosition storage pos = positions[vault][user];
        uint256 acc = pool.accRewardPerShare;
        if (pool.totalStaked != 0) {
            uint256 earned = IIndexYieldVault(vault).earned(address(this));
            acc += earned.fullMulDiv(ACC_SCALE, pool.totalStaked);
        }
        return pos.accrued + pos.staked.fullMulDiv(acc - pos.paid, ACC_SCALE);
    }

    struct SharePlan {
        uint256 maxNet;
        uint256 targetRedeem;
        uint256 toRedeem;
    }

    function _repayFromVaultShares(
        UserPosition storage pos,
        address user,
        address shareToken,
        uint256 available,
        uint256 maxSharesToRedeem
    ) internal returns (uint256 debtRepaid, uint256 sharesReturned, uint256 keeperPaid) {
        (uint128 borrowShares, uint256 debtAssets) = _liveDebt(pos.marketParams, pos.borrower);
        if (borrowShares == 0) {
            pos.accrued = 0;
            keeperPaid = available * pos.keeperBountyBps / 10_000;
            if (keeperPaid != 0) shareToken.safeTransfer(msg.sender, keeperPaid);
            sharesReturned = available - keeperPaid;
            if (sharesReturned != 0) shareToken.safeTransfer(user, sharesReturned);
            return (0, sharesReturned, keeperPaid);
        }

        SharePlan memory plan =
            _planShareRedeem(pos, shareToken, available, debtAssets, maxSharesToRedeem);
        if (plan.toRedeem == 0) revert LendingVaultIlliquid();

        uint256 loanReceived =
            _redeemVaultShares(shareToken, pos.marketParams.loanToken, plan.toRedeem);
        uint256 unusedShares;
        (keeperPaid, unusedShares) =
            _settleShareAccounting(pos, user, shareToken, available, plan);

        uint256 overflowLoan;
        (debtRepaid, overflowLoan, sharesReturned) = _repayAndOverflow(pos, user, loanReceived);
        sharesReturned += unusedShares + overflowLoan;
    }

    function _planShareRedeem(
        UserPosition storage pos,
        address shareToken,
        uint256 available,
        uint256 debtAssets,
        uint256 maxSharesToRedeem
    ) internal view returns (SharePlan memory plan) {
        plan.maxNet =
            available - (available * pos.keeperBountyBps / 10_000);
        uint256 sharesNeeded = IMorphoVault(shareToken).previewWithdraw(debtAssets);
        plan.targetRedeem = sharesNeeded < plan.maxNet ? sharesNeeded : plan.maxNet;
        plan.toRedeem = _clampRedeemable(shareToken, plan.targetRedeem, maxSharesToRedeem);
    }

    function _redeemVaultShares(address shareToken, address loanToken, uint256 toRedeem)
        internal
        returns (uint256 loanReceived)
    {
        uint256 loanBefore = loanToken.balanceOf(address(this));
        try IMorphoVault(shareToken).redeem(toRedeem, address(this), address(this)) { }
        catch {
            revert LendingVaultIlliquid();
        }
        loanReceived = loanToken.balanceOf(address(this)) - loanBefore;
        // A chunk worth less than one loan-token unit would burn shares for nothing.
        if (loanReceived == 0) revert RedeemedNothing();
    }

    function _settleShareAccounting(
        UserPosition storage pos,
        address user,
        address shareToken,
        uint256 available,
        SharePlan memory plan
    ) internal returns (uint256 keeperPaid, uint256 unusedShares) {
        if (plan.toRedeem < plan.targetRedeem) {
            uint256 grossUsed = plan.toRedeem.fullMulDiv(10_000, 10_000 - pos.keeperBountyBps);
            if (grossUsed > available) grossUsed = available;
            keeperPaid = grossUsed - plan.toRedeem;
            pos.accrued = available - grossUsed;
        } else {
            pos.accrued = 0;
            keeperPaid = available * pos.keeperBountyBps / 10_000;
            unusedShares = plan.maxNet - plan.toRedeem;
            if (unusedShares != 0) shareToken.safeTransfer(user, unusedShares);
        }
        if (keeperPaid != 0) shareToken.safeTransfer(msg.sender, keeperPaid);
    }

    function _clampRedeemable(address shareToken, uint256 target, uint256 callerCap)
        internal
        view
        returns (uint256 toRedeem)
    {
        toRedeem = callerCap < target ? callerCap : target;
        // Standard ERC-4626 vaults report available liquidity via `maxRedeem`. Morpho Vault V2
        // may return 0 by design even when liquid, so only clamp when `cap > 0`.
        try IMorphoVault(shareToken).maxRedeem(address(this)) returns (uint256 cap) {
            if (cap != 0) {
                if (cap < toRedeem) toRedeem = cap;
            }
        } catch { }
    }

    function _repayAndOverflow(UserPosition storage pos, address user, uint256 loanAmount)
        internal
        returns (uint256 debtRepaid, uint256 overflowLent, uint256 surplusReturned)
    {
        IMorpho.MarketParams memory mp = pos.marketParams;
        (uint128 borrowShares, uint256 debtAssets) = _liveDebt(mp, pos.borrower);

        if (borrowShares != 0) {
            if (loanAmount != 0) {
                debtRepaid =
                    _executeMorphoRepay(mp, pos.borrower, borrowShares, debtAssets, loanAmount);
            }
        }
        uint256 surplus = loanAmount - debtRepaid;
        if (surplus == 0) return (debtRepaid, 0, 0);

        address ov = pos.overflowVault;
        if (ov != address(0)) {
            mp.loanToken.safeApproveWithRetry(ov, surplus);
            // Morpho Vault V2 (including Borro & Longbow vaults) may return 0 for `maxDeposit`,
            // so attempt `deposit` directly (with optional ERC-8021 suffix) and fall back cleanly.
            (bool deposited,) = ERC8021Lib.tryDepositVault(ov, surplus, user, _builderSuffix);
            mp.loanToken.safeApprove(ov, 0);
            if (deposited) return (debtRepaid, surplus, 0);
        }
        mp.loanToken.safeTransfer(user, surplus);
        return (debtRepaid, 0, surplus);
    }

    function _executeMorphoRepay(
        IMorpho.MarketParams memory mp,
        address borrower,
        uint128 borrowShares,
        uint256 debtAssets,
        uint256 available
    ) internal returns (uint256 repaid) {
        bytes memory suffix = _builderSuffix;
        if (available >= debtAssets) {
            mp.loanToken.safeApproveWithRetry(address(morpho), debtAssets);
            (repaid,) = ERC8021Lib.repayMorpho(
                address(morpho), mp, 0, borrowShares, borrower, suffix
            );
            mp.loanToken.safeApprove(address(morpho), 0);
            return repaid;
        }
        mp.loanToken.safeApproveWithRetry(address(morpho), available);
        (repaid,) = ERC8021Lib.repayMorpho(address(morpho), mp, available, 0, borrower, suffix);
        mp.loanToken.safeApprove(address(morpho), 0);
    }

    function _liveDebt(IMorpho.MarketParams memory mp, address borrower)
        internal
        returns (uint128 borrowShares, uint256 debtAssets)
    {
        morpho.accrueInterest(mp);
        bytes32 id = keccak256(abi.encode(mp));
        (, borrowShares,) = morpho.position(id, borrower);
        if (borrowShares == 0) return (0, 0);
        (,, uint128 totalBorrowAssets, uint128 totalBorrowShares,,) = morpho.market(id);
        debtAssets = uint256(borrowShares)
            .fullMulDivUp(
                uint256(totalBorrowAssets) + MORPHO_VIRTUAL_ASSETS,
                uint256(totalBorrowShares) + MORPHO_VIRTUAL_SHARES
            );
    }

    function _syncAndSettle(address vault, address user) internal {
        VaultPool storage pool = pools[vault];
        if (pool.totalStaked != 0) {
            // Credit what actually arrived, not what the vault reports.
            address rewardTok = IIndexYieldVault(vault).outputToken();
            uint256 before = rewardTok.balanceOf(address(this));
            IIndexYieldVault(vault).claim();
            uint256 claimed = rewardTok.balanceOf(address(this)) - before;
            if (claimed != 0) {
                pool.accRewardPerShare += claimed.fullMulDiv(ACC_SCALE, pool.totalStaked);
            }
        }
        UserPosition storage pos = positions[vault][user];
        if (pos.staked != 0) {
            pos.accrued += pos.staked.fullMulDiv(pool.accRewardPerShare - pos.paid, ACC_SCALE);
        }
        pos.paid = pool.accRewardPerShare;
    }

    function _verifyVault(address vault) internal view {
        if (vault == address(0)) revert ZeroAddress();
        if (!vaultFactory.isVault(vault)) revert UnknownVault();
    }

    function _checkRewardCompatibility(address vault, address loanToken)
        internal
        view
        returns (bool isShare)
    {
        address rewardTok = IIndexYieldVault(vault).outputToken();
        if (rewardTok == loanToken) return false;
        try IMorphoVault(rewardTok).asset() returns (address underlying) {
            if (underlying == loanToken) return true;
        } catch { }
        revert IncompatibleReward();
    }

    function _pullExact(address token, uint256 amount) internal {
        uint256 before = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        if (token.balanceOf(address(this)) != before + amount) revert TransferMismatch();
    }
}
