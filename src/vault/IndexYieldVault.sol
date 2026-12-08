// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IIndexPool } from "../interfaces/IIndexPool.sol";
import { IIndexYieldVault } from "../interfaces/IIndexYieldVault.sol";
import { IYieldStrategy } from "../interfaces/IYieldStrategy.sol";

/// @notice Pooled ERC-4626-compatible vault over an SZR `IndexPool` share token.
/// @dev Holds `IndexPool` shares directly, separates compounding `growthIndex()` yield using a
/// strict high-water mark so principal invariant is preserved, and routes harvested yield shares
/// to an immutable `IYieldStrategy`. Strategy output streams pro-rata to vault shareholders over
/// `rewardPeriod` to prevent deposit-before-harvest sniping. Withdrawals never call the strategy
/// or oracle and can never be paused.
contract IndexYieldVault is ERC20, ReentrancyGuard, IIndexYieldVault {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    struct Config {
        string name;
        string symbol;
        address indexPool;
        address strategy;
        address curator;
        uint64 rewardPeriod;
        uint16 feeBps;
        uint16 keeperBountyBps;
        uint256 minHarvestShares;
    }

    struct RewardState {
        uint256 acc;
        uint256 rate;
        uint256 owed;
        uint256 feeOwed;
        uint64 end;
        uint64 last;
    }

    struct HolderState {
        uint256 paid;
        uint256 accrued;
    }

    uint256 public constant DEAD_SHARES = 1e6;
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    /// Minimum pool share supply required before reading `growthIndex()`, preventing coarse
    /// readings if the underlying `IndexPool` is emptied near `DEAD_SHARES`.
    uint256 public constant MIN_POOL_SUPPLY = 1e12;

    uint64 public constant MIN_REWARD_PERIOD = 1 hours;
    uint64 public constant MAX_REWARD_PERIOD = 30 days;
    uint16 public constant MAX_FEE_BPS = 2_000;
    uint16 public constant MAX_KEEPER_BOUNTY_BPS = 500;

    uint256 internal constant ACC_SCALE = 1e36;
    uint256 internal constant RATE_SCALE = 1e18;
    uint256 internal constant MAX_BALANCE = type(uint128).max;
    uint256 internal constant BALANCE_GAS = 50_000;

    address public immutable indexPool;
    address public immutable strategy;
    address public immutable outputToken;
    uint64 public immutable rewardPeriod;

    string internal vaultName;
    string internal vaultSymbol;

    address public curator;
    address public nominee;
    bool public depositsPaused;
    uint256 public depositCap = type(uint256).max;
    uint16 public feeBps;
    uint16 public keeperBountyBps;
    uint256 public minHarvestShares;

    uint256 public principalShares;
    uint256 public pendingYieldShares;
    uint256 public lastGrowthIndex;

    RewardState internal reward;
    mapping(address holder => HolderState) internal holders;

    error ZeroAddress();
    error ZeroAmount();
    error NotCurator();
    error InvalidStrategy();
    error InvalidRewardPeriod();
    error InvalidFee();
    error InvalidKeeperBounty();
    error AlreadySeeded();
    error NotSeeded();
    error SeedTooSmall();
    error PoolNotReady();
    error DepositsPaused();
    error DepositCapExceeded();
    error TransferMismatch();
    error NothingToHarvest();
    error BelowMinHarvest();

    event Seeded(
        address indexed curator, address indexed receiver, uint256 assets, uint256 shares
    );
    event Deposit(
        address indexed sender, address indexed owner, uint256 assets, uint256 shares
    );
    event Withdraw(
        address indexed sender,
        address indexed receiver,
        address indexed owner,
        uint256 assets,
        uint256 shares
    );
    event YieldAccrued(uint256 yieldShares, uint256 growthIndex, uint256 remainingPrincipal);
    event Harvested(
        address indexed keeper,
        uint256 sharesHarvested,
        uint256 outputReceived,
        uint256 keeperPaid
    );
    event RewardBooked(uint256 fresh, uint256 fee);
    event RewardClaimed(address indexed holder, address indexed recipient, uint256 amount);
    event FeeClaimed(address indexed curator, uint256 amount);
    event CuratorNominated(address indexed next);
    event CuratorSet(address indexed next);
    event DepositsPausedSet(bool paused);
    event DepositCapSet(uint256 maxSupply);
    event FeeLowered(uint16 newFeeBps);
    event KeeperBountyLowered(uint16 newBountyBps);
    event MinHarvestSharesSet(uint256 newMinHarvestShares);

    constructor(Config memory cfg) {
        if (cfg.indexPool == address(0)) revert ZeroAddress();
        if (cfg.strategy == address(0)) revert ZeroAddress();
        if (cfg.curator == address(0)) revert ZeroAddress();
        if (cfg.rewardPeriod < MIN_REWARD_PERIOD) revert InvalidRewardPeriod();
        if (cfg.rewardPeriod > MAX_REWARD_PERIOD) revert InvalidRewardPeriod();
        if (cfg.feeBps > MAX_FEE_BPS) revert InvalidFee();
        if (cfg.keeperBountyBps > MAX_KEEPER_BOUNTY_BPS) revert InvalidKeeperBounty();
        if (IYieldStrategy(cfg.strategy).indexPool() != cfg.indexPool) {
            revert InvalidStrategy();
        }
        address out = IYieldStrategy(cfg.strategy).outputToken();
        if (out == address(0)) revert InvalidStrategy();

        vaultName = cfg.name;
        vaultSymbol = cfg.symbol;
        indexPool = cfg.indexPool;
        strategy = cfg.strategy;
        outputToken = out;
        rewardPeriod = cfg.rewardPeriod;
        curator = cfg.curator;
        feeBps = cfg.feeBps;
        keeperBountyBps = cfg.keeperBountyBps;
        minHarvestShares = cfg.minHarvestShares;
    }

    modifier onlyCurator() {
        if (msg.sender != curator) revert NotCurator();
        _;
    }

    function name() public view override returns (string memory) {
        return vaultName;
    }

    function symbol() public view override returns (string memory) {
        return vaultSymbol;
    }

    function _givePermit2InfiniteAllowance() internal pure override returns (bool) {
        return false;
    }

    // -------------------------------------------------------------------------
    // Curator controls (bounded; withdrawals can never be blocked)
    // -------------------------------------------------------------------------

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

    function setDepositsPaused(bool paused) external onlyCurator {
        depositsPaused = paused;
        emit DepositsPausedSet(paused);
    }

    function setDepositCap(uint256 maxSupply) external onlyCurator {
        depositCap = maxSupply;
        emit DepositCapSet(maxSupply);
    }

    function lowerFee(uint16 newFeeBps) external onlyCurator {
        if (newFeeBps > feeBps) revert InvalidFee();
        feeBps = newFeeBps;
        emit FeeLowered(newFeeBps);
    }

    function lowerKeeperBounty(uint16 newBountyBps) external onlyCurator {
        if (newBountyBps > keeperBountyBps) revert InvalidKeeperBounty();
        keeperBountyBps = newBountyBps;
        emit KeeperBountyLowered(newBountyBps);
    }

    function setMinHarvestShares(uint256 newMinHarvestShares) external onlyCurator {
        minHarvestShares = newMinHarvestShares;
        emit MinHarvestSharesSet(newMinHarvestShares);
    }

    // -------------------------------------------------------------------------
    // Seeding and ERC-4626 principal operations
    // -------------------------------------------------------------------------

    /// @notice First deposit by the curator. Locks `DEAD_SHARES` and records the starting
    /// `growthIndex()` high-water mark.
    function seed(uint256 assets, address receiver)
        external
        nonReentrant
        onlyCurator
        returns (uint256 shares)
    {
        if (totalSupply() != 0) revert AlreadySeeded();
        if (receiver == address(0)) revert ZeroAddress();
        if (assets <= DEAD_SHARES) revert SeedTooSmall();
        if (assets > depositCap) revert DepositCapExceeded();
        (bool ok, uint256 current) = _safeReadGrowthIndex();
        if (!ok) revert PoolNotReady();

        lastGrowthIndex = current;
        _pull(indexPool, assets);
        principalShares = assets;
        shares = assets - DEAD_SHARES;
        _mint(DEAD, DEAD_SHARES);
        _mint(receiver, shares);
        emit Seeded(msg.sender, receiver, assets, shares);
        emit Deposit(msg.sender, receiver, assets, shares);
    }

    function deposit(uint256 assets, address receiver)
        external
        nonReentrant
        returns (uint256 shares)
    {
        _checkDepositOpen(receiver);
        if (assets == 0) revert ZeroAmount();
        _accrueYield();
        _checkpoint();
        uint256 supply = totalSupply();
        shares = assets.fullMulDiv(supply, principalShares);
        if (shares == 0) revert ZeroAmount();
        if (supply + shares > depositCap) revert DepositCapExceeded();
        _pull(indexPool, assets);
        principalShares += assets;
        _mint(receiver, shares);
        emit Deposit(msg.sender, receiver, assets, shares);
    }

    function mint(uint256 shares, address receiver)
        external
        nonReentrant
        returns (uint256 assets)
    {
        _checkDepositOpen(receiver);
        if (shares == 0) revert ZeroAmount();
        _accrueYield();
        _checkpoint();
        uint256 supply = totalSupply();
        if (supply + shares > depositCap) revert DepositCapExceeded();
        assets = shares.fullMulDivUp(principalShares, supply);
        if (assets == 0) revert ZeroAmount();
        _pull(indexPool, assets);
        principalShares += assets;
        _mint(receiver, shares);
        emit Deposit(msg.sender, receiver, assets, shares);
    }

    function withdraw(uint256 assets, address receiver, address owner)
        external
        nonReentrant
        returns (uint256 shares)
    {
        if (receiver == address(0)) revert ZeroAddress();
        if (owner == address(0)) revert ZeroAddress();
        if (assets == 0) revert ZeroAmount();
        uint256 supply = totalSupply();
        if (supply == 0) revert NotSeeded();
        _accrueYield();
        _checkpoint();
        shares = assets.fullMulDivUp(supply, principalShares);
        if (shares == 0) revert ZeroAmount();
        if (msg.sender != owner) _spendAllowance(owner, msg.sender, shares);
        _burn(owner, shares);
        principalShares -= assets;
        indexPool.safeTransfer(receiver, assets);
        emit Withdraw(msg.sender, receiver, owner, assets, shares);
    }

    function redeem(uint256 shares, address receiver, address owner)
        external
        nonReentrant
        returns (uint256 assets)
    {
        if (receiver == address(0)) revert ZeroAddress();
        if (owner == address(0)) revert ZeroAddress();
        if (shares == 0) revert ZeroAmount();
        uint256 supply = totalSupply();
        if (supply == 0) revert NotSeeded();
        _accrueYield();
        _checkpoint();
        if (msg.sender != owner) _spendAllowance(owner, msg.sender, shares);
        assets = shares.fullMulDiv(principalShares, supply);
        if (assets == 0) revert ZeroAmount();
        _burn(owner, shares);
        principalShares -= assets;
        indexPool.safeTransfer(receiver, assets);
        emit Withdraw(msg.sender, receiver, owner, assets, shares);
    }

    /// @notice Redeems `shares` of principal and claims accrued strategy output in one call.
    function redeemAndClaim(uint256 shares, address receiver)
        external
        nonReentrant
        returns (uint256 assets, uint256 rewardPaid)
    {
        if (receiver == address(0)) revert ZeroAddress();
        if (shares == 0) revert ZeroAmount();
        uint256 supply = totalSupply();
        if (supply == 0) revert NotSeeded();
        _accrueYield();
        _checkpoint();
        assets = shares.fullMulDiv(principalShares, supply);
        if (assets == 0) revert ZeroAmount();
        _burn(msg.sender, shares);
        principalShares -= assets;
        indexPool.safeTransfer(receiver, assets);
        emit Withdraw(msg.sender, receiver, msg.sender, assets, shares);

        rewardPaid = holders[msg.sender].accrued;
        if (rewardPaid != 0) _payReward(msg.sender, receiver, rewardPaid);
    }

    // -------------------------------------------------------------------------
    // Yield accrual, permissionless harvest, and reward claims
    // -------------------------------------------------------------------------

    /// @notice Separates accrued `IndexPool` growth into `pendingYieldShares` without invoking
    /// the strategy.
    function accrue() external nonReentrant returns (uint256 accrued) {
        return _accrueYield();
    }

    /// @notice Permissionless harvest. Sends `pendingYieldShares` to `strategy`, pays any keeper
    /// bounty out of returned `outputToken`, and streams the net proceeds to shareholders.
    function harvest(bytes calldata strategyData)
        external
        returns (uint256 sharesHarvested, uint256 outputReceived, uint256 keeperPaid)
    {
        return harvest(type(uint256).max, strategyData);
    }

    /// @notice As `harvest`, converting at most `maxShares`. Lets keepers work through a
    /// backlog larger than the pool's swap depth or outflow limit in pieces.
    function harvest(uint256 maxShares, bytes calldata strategyData)
        public
        nonReentrant
        returns (uint256 sharesHarvested, uint256 outputReceived, uint256 keeperPaid)
    {
        uint256 supply = totalSupply();
        if (supply <= DEAD_SHARES) revert NotSeeded();
        _accrueYield();
        _checkpoint();
        sharesHarvested = pendingYieldShares;
        if (sharesHarvested > maxShares) sharesHarvested = maxShares;
        if (sharesHarvested == 0) revert NothingToHarvest();
        if (sharesHarvested < minHarvestShares) revert BelowMinHarvest();

        pendingYieldShares -= sharesHarvested;
        indexPool.safeTransfer(strategy, sharesHarvested);

        uint256 beforeOut = outputToken.balanceOf(address(this));
        IYieldStrategy(strategy).executeHarvest(sharesHarvested, strategyData);
        uint256 afterOut = outputToken.balanceOf(address(this));
        if (afterOut > beforeOut) outputReceived = afterOut - beforeOut;

        if (outputReceived != 0) {
            keeperPaid = outputReceived * keeperBountyBps / 10_000;
            if (keeperPaid != 0) outputToken.safeTransfer(msg.sender, keeperPaid);
            _bookRewards(supply);
        }
        emit Harvested(msg.sender, sharesHarvested, outputReceived, keeperPaid);
    }

    /// @notice Books any `outputToken` delivered asynchronously after a harvest (e.g. a strategy
    /// sweep) into the reward stream.
    function syncRewards() external nonReentrant returns (uint256 booked) {
        uint256 supply = totalSupply();
        if (supply <= DEAD_SHARES) return 0;
        return _bookRewards(supply);
    }

    function claim() external nonReentrant returns (uint256 paid) {
        return _claimTo(msg.sender);
    }

    function claimTo(address recipient) external nonReentrant returns (uint256 paid) {
        if (recipient == address(0)) revert ZeroAddress();
        return _claimTo(recipient);
    }

    function claimFee() external nonReentrant returns (uint256 paid) {
        _checkpoint();
        paid = reward.feeOwed;
        if (paid == 0) return 0;
        reward.feeOwed = 0;
        reward.owed -= paid;
        outputToken.safeTransfer(curator, paid);
        emit FeeClaimed(curator, paid);
    }

    // -------------------------------------------------------------------------
    // Views (ERC-4626 + reward introspection)
    // -------------------------------------------------------------------------

    function asset() external view returns (address) {
        return indexPool;
    }

    function totalAssets() public view returns (uint256) {
        return principalShares - _previewAccrual();
    }

    function harvestableYieldShares() external view returns (uint256) {
        return pendingYieldShares + _previewAccrual();
    }

    function convertToShares(uint256 assets) public view returns (uint256) {
        uint256 supply = totalSupply();
        uint256 live = totalAssets();
        if (supply == 0) return assets;
        if (live == 0) return assets;
        return assets.fullMulDiv(supply, live);
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0) return shares;
        return shares.fullMulDiv(totalAssets(), supply);
    }

    function maxDeposit(address) external view returns (uint256) {
        if (depositsPaused) return 0;
        (bool ok,) = _safeReadGrowthIndex();
        if (!ok) return 0;
        uint256 supply = totalSupply();
        if (supply == 0) return 0;
        if (supply >= depositCap) return 0;
        uint256 room = depositCap - supply;
        if (room == type(uint256).max) return type(uint256).max;
        return room.fullMulDiv(totalAssets(), supply);
    }

    function maxMint(address) external view returns (uint256) {
        if (depositsPaused) return 0;
        (bool ok,) = _safeReadGrowthIndex();
        if (!ok) return 0;
        uint256 supply = totalSupply();
        if (supply == 0) return 0;
        if (supply >= depositCap) return 0;
        return depositCap - supply;
    }

    function maxWithdraw(address owner) external view returns (uint256) {
        return convertToAssets(balanceOf(owner));
    }

    function maxRedeem(address owner) external view returns (uint256) {
        return balanceOf(owner);
    }

    function previewDeposit(uint256 assets) external view returns (uint256) {
        return convertToShares(assets);
    }

    function previewMint(uint256 shares) external view returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0) return shares;
        return shares.fullMulDivUp(totalAssets(), supply);
    }

    function previewWithdraw(uint256 assets) external view returns (uint256) {
        uint256 supply = totalSupply();
        uint256 live = totalAssets();
        if (supply == 0) return assets;
        if (live == 0) return assets;
        return assets.fullMulDivUp(supply, live);
    }

    function previewRedeem(uint256 shares) external view returns (uint256) {
        return convertToAssets(shares);
    }

    function earned(address holder) external view returns (uint256) {
        (uint256 acc,) = _streamed(totalSupply());
        HolderState storage entry = holders[holder];
        return entry.accrued + balanceOf(holder).fullMulDiv(acc - entry.paid, ACC_SCALE);
    }

    function rewardRate() external view returns (uint256) {
        return block.timestamp < reward.end ? reward.rate : 0;
    }

    function rewardOwed() external view returns (uint256) {
        return reward.owed;
    }

    function feeOwed() external view returns (uint256) {
        return reward.feeOwed;
    }

    // -------------------------------------------------------------------------
    // Internal accounting
    // -------------------------------------------------------------------------

    function _checkDepositOpen(address receiver) internal view {
        if (receiver == address(0)) revert ZeroAddress();
        if (depositsPaused) revert DepositsPaused();
        if (totalSupply() == 0) revert NotSeeded();
        // With the index unreadable, yield cannot be split off first, and the new principal
        // would later be skimmed for growth it never earned.
        (bool ok,) = _safeReadGrowthIndex();
        if (!ok) revert PoolNotReady();
    }

    /// @dev Separates index-share growth into `pendingYieldShares` using a strict high-water mark.
    /// Never reverts so withdrawals stay live even if the underlying `IndexPool` is unreadable.
    function _accrueYield() internal returns (uint256 yieldShares) {
        uint256 principal = principalShares;
        uint256 baseline = lastGrowthIndex;
        if (principal == 0) return 0;
        if (baseline == 0) return 0;
        (bool ok, uint256 current) = _safeReadGrowthIndex();
        if (!ok) return 0;
        if (current <= baseline) return 0;
        yieldShares = principal.fullMulDiv(current - baseline, current);
        if (yieldShares == 0) return 0;
        principalShares = principal - yieldShares;
        pendingYieldShares += yieldShares;
        lastGrowthIndex = current;
        emit YieldAccrued(yieldShares, current, principal - yieldShares);
    }

    function _previewAccrual() internal view returns (uint256) {
        uint256 principal = principalShares;
        uint256 baseline = lastGrowthIndex;
        if (principal == 0) return 0;
        if (baseline == 0) return 0;
        (bool ok, uint256 current) = _safeReadGrowthIndex();
        if (!ok) return 0;
        if (current <= baseline) return 0;
        return principal.fullMulDiv(current - baseline, current);
    }

    function _safeReadGrowthIndex() internal view returns (bool ok, uint256 current) {
        uint256 poolSupply;
        try IIndexPool(indexPool).totalSupply() returns (uint256 s) {
            poolSupply = s;
        } catch {
            return (false, 0);
        }
        if (poolSupply < MIN_POOL_SUPPLY) return (false, 0);
        try IIndexPool(indexPool).growthIndex() returns (uint256 idx) {
            if (idx == 0) return (false, 0);
            return (true, idx);
        } catch {
            return (false, 0);
        }
    }

    function _checkpoint() internal {
        uint256 supply = totalSupply();
        if (supply <= DEAD_SHARES) return;
        _bookRewards(supply);
    }

    function _bookRewards(uint256 supply) internal returns (uint256 fresh) {
        (reward.acc, reward.last) = _streamed(supply);
        (bool ok, uint256 held) = _readBalance(outputToken);
        if (!ok) return 0;
        uint256 reserved = reward.owed;
        if (outputToken == indexPool) reserved += principalShares + pendingYieldShares;
        if (held <= reserved) return 0;
        fresh = held - reserved;
        uint256 fee = fresh * feeBps / 10_000;
        uint256 left;
        uint256 span = rewardPeriod;
        if (block.timestamp < reward.end) {
            uint256 remaining = reward.end - block.timestamp;
            left = reward.rate * remaining / RATE_SCALE;
            if (left != 0) span = (left * remaining + fresh * rewardPeriod) / (left + fresh);
        }
        reward.feeOwed += fee;
        reward.owed += fresh;
        reward.rate = (left + fresh - fee) * RATE_SCALE / span;
        reward.end = uint64(block.timestamp + span);
        reward.last = uint64(block.timestamp);
        emit RewardBooked(fresh, fee);
    }

    function _streamed(uint256 supply) internal view returns (uint256 acc, uint64 last) {
        acc = reward.acc;
        last = reward.last;
        if (supply == 0) return (acc, last);
        uint64 stop = uint64(block.timestamp);
        if (stop > reward.end) stop = reward.end;
        if (stop <= last) return (acc, last);
        acc += (reward.rate * (stop - last)).fullMulDiv(RATE_SCALE, supply);
        last = stop;
    }

    function _settle(address holder) internal {
        HolderState storage entry = holders[holder];
        uint256 acc = reward.acc;
        uint256 bal = balanceOf(holder);
        if (bal != 0) entry.accrued += bal.fullMulDiv(acc - entry.paid, ACC_SCALE);
        entry.paid = acc;
    }

    function _claimTo(address recipient) internal returns (uint256 paid) {
        _checkpoint();
        _settle(msg.sender);
        paid = holders[msg.sender].accrued;
        if (paid != 0) _payReward(msg.sender, recipient, paid);
    }

    function _payReward(address holder, address recipient, uint256 amount) internal {
        holders[holder].accrued -= amount;
        reward.owed -= amount;
        outputToken.safeTransfer(recipient, amount);
        emit RewardClaimed(holder, recipient, amount);
    }

    /// @dev Settles reward accumulators before any share mint, burn, or transfer using only
    /// pure stream math (no external calls) so transfers never re-enter or fail.
    function _beforeTokenTransfer(address from, address to, uint256) internal override {
        uint256 supply = totalSupply();
        if (supply != 0) (reward.acc, reward.last) = _streamed(supply);
        if (from != address(0)) _settle(from);
        if (to != address(0)) _settle(to);
    }

    function _pull(address token, uint256 amount) internal {
        uint256 before = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        if (token.balanceOf(address(this)) != before + amount) revert TransferMismatch();
    }

    function _readBalance(address token) internal view returns (bool ok, uint256 amount) {
        uint256 cap = BALANCE_GAS;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, 0x70a0823100000000000000000000000000000000000000000000000000000000)
            mstore(add(ptr, 4), address())
            mstore(add(ptr, 0x24), 0)
            ok := staticcall(cap, token, ptr, 0x24, add(ptr, 0x24), 0x20)
            ok := and(ok, iszero(lt(returndatasize(), 0x20)))
            amount := mload(add(ptr, 0x24))
        }
        if (amount > MAX_BALANCE) ok = false;
        if (!ok) amount = 0;
    }
}
