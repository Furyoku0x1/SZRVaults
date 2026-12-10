// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IIndexPools, IIndexShare } from "../interfaces/IIndexPools.sol";
import { IIndexYieldVault } from "../interfaces/IIndexYieldVault.sol";
import { IYieldStrategy } from "../interfaces/IYieldStrategy.sol";

/// @notice Pooled ERC-4626-compatible vault over an SZR `IndexPools` pool share token.
/// @dev Holds pool shares 1:1 with its own shares. The yield is the swap fees and donations the
/// singleton pays the vault through `collect`, in the pool's tokens. Fees travel with a share
/// transfer, so the vault collects before any share enters or leaves: strictly on deposit
/// (a fee token that cannot be paid would let a flash depositor take the stuck fees) and
/// best effort, gas-capped, on withdrawal (a fee token can never block an exit). Harvest
/// approves the collected tokens to an immutable `IYieldStrategy`, which pulls them. Strategy
/// output streams pro-rata to vault shareholders over `rewardPeriod` to prevent
/// deposit-before-harvest sniping. Withdrawals never call the strategy or oracle and can never
/// be paused. Spec: `docs/specs/index-pools-port.md`.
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

    /// Gas forwarded to a best-effort `collect`: `COLLECT_GAS_BASE + COLLECT_GAS_PER_TOKEN * n`
    /// for all `n` fee tokens at once, `COLLECT_GAS_ONE` for one. Least gas at which `collect`
    /// succeeded in the worst state (first collect into a holder that holds none of the
    /// tokens, fees earned and a donation releasing on every token), measured under the
    /// Amsterdam rules (`FOUNDRY_PROFILE=amsterdam`, `test_measureCollectGas`,
    /// `test_measureHeavyCollectGas`), against the caps:
    /// - all of 2 tokens 604,208 (cap 1,260,000); all of 8 tokens 2,346,513 (cap 4,920,000);
    ///   all of 8 tokens that each cost +300,000 gas per transfer 4,823,455, or two extra new
    ///   storage slots 4,178,032, so a heavier real token still passes the all-token try.
    /// - one token (it still releases and syncs every token) 340,618 of 2, 501,376 of 8,
    ///   618,870 / 732,630 with one / two extra new slots (cap 760,000).
    /// The budget is the transaction cap: a redeem with every token burning gas pays every cap,
    /// 4,920,000 + 8 * 760,000 = 11,000,000 for 8 tokens, and the hardest such redeem
    /// (stream running, operator, first-time receiver) measured 14,330,296, which still fits
    /// when given 2,000,000 less than the 16,777,216 cap, directly or through a forwarder
    /// (`test_livenessBoundWorstState8Tokens`). The all-token cap took the headroom; a larger
    /// one-token cap would not fit beside it. Tokens heavier still fail the capped tries, and
    /// the next strict deposit collects them with all gas.
    uint256 public constant COLLECT_GAS_BASE = 40_000;
    uint256 public constant COLLECT_GAS_PER_TOKEN = 610_000;
    uint256 public constant COLLECT_GAS_ONE = 760_000;
    /// Gas kept back at each capped try for the CALL itself and the 1/64 rule.
    uint256 internal constant COLLECT_GAS_MARGIN = 20_000;

    uint64 public constant MIN_REWARD_PERIOD = 1 hours;
    uint64 public constant MAX_REWARD_PERIOD = 30 days;
    uint16 public constant MAX_FEE_BPS = 2_000;
    uint16 public constant MAX_KEEPER_BOUNTY_BPS = 500;

    uint256 internal constant ACC_SCALE = 1e36;
    uint256 internal constant RATE_SCALE = 1e18;
    uint256 internal constant MAX_BALANCE = type(uint128).max;
    uint256 internal constant BALANCE_GAS = 50_000;

    address public immutable indexPool;
    IIndexPools public immutable pools;
    uint256 public immutable poolId;
    /// Gas forwarded to a best-effort `collect` of every fee token.
    uint256 public immutable collectGasAll;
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

    /// Pool shares deposited. Never read from `balanceOf`, so donated shares are not principal.
    uint256 public principalShares;
    /// The pool's tokens, fixed at pool creation; `collect` pays fees in these.
    address[] internal feeTokenList;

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
    error UnknownPool();
    error NestedPool();
    error ShareAsOutput();
    error CollectFailed();
    error InsufficientGas();
    error LengthMismatch();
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
    event Harvested(
        address indexed keeper, uint256[] amounts, uint256 outputReceived, uint256 keeperPaid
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
        (IIndexPools pools_, uint256 poolId_) = _initPool(cfg.indexPool, out);

        vaultName = cfg.name;
        vaultSymbol = cfg.symbol;
        indexPool = cfg.indexPool;
        pools = pools_;
        poolId = poolId_;
        collectGasAll = COLLECT_GAS_BASE + COLLECT_GAS_PER_TOKEN * feeTokenList.length;
        strategy = cfg.strategy;
        outputToken = out;
        rewardPeriod = cfg.rewardPeriod;
        curator = cfg.curator;
        feeBps = cfg.feeBps;
        keeperBountyBps = cfg.keeperBountyBps;
        minHarvestShares = cfg.minHarvestShares;
    }

    /// @dev Resolves the share's singleton and pool id and stores the fee token list. Refuses
    /// a nested pool (some fees would be unswappable inner-pool tokens) and an `outputToken`
    /// that is a pool share (every reward payout would move fees with it).
    function _initPool(address share, address out)
        internal
        returns (IIndexPools pools_, uint256 poolId_)
    {
        pools_ = IIndexPools(IIndexShare(share).pools());
        if (address(pools_) == address(0)) revert ZeroAddress();
        poolId_ = pools_.idOf(share);
        if (poolId_ == 0) revert UnknownPool();
        if (pools_.idOf(out) != 0) revert ShareAsOutput();
        address[] memory list = pools_.tokens(poolId_);
        for (uint256 index; index < list.length; index++) {
            if (pools_.idOf(list[index]) != 0) revert NestedPool();
        }
        feeTokenList = list;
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

    /// @notice First deposit by the curator. Locks `DEAD_SHARES`. Collects first, strictly, so
    /// fees on donated shares are the vault's and not the seeder's.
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
        _collectStrict();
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
        _collectStrict();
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
        _collectStrict();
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
        _collect();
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
        _collect();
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
        _collect();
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

    /// @notice Permissionless best-effort collect of the vault's fees, booking any collected
    /// `outputToken` into the reward stream. Returns false when the all-token collect failed
    /// and the per-token retries ran; some token may then still be uncollected.
    function collectFees() external nonReentrant returns (bool allCollected) {
        allCollected = _collect();
        _checkpoint();
    }

    /// @notice Permissionless harvest of the full balance of every fee token but `outputToken`.
    /// Approves them to `strategy`, which pulls what it uses; pays any keeper bounty out of
    /// returned `outputToken` and streams the net proceeds to shareholders.
    /// @dev Reads and hands over every fee token, so one token whose `balanceOf` or transfer
    /// reverts (paused, blocklisted, out of gas) makes this overload revert. Keepers then use
    /// the `maxAmounts` overload with a 0 for that token; withdrawals are never affected.
    function harvest(bytes calldata strategyData)
        external
        nonReentrant
        returns (uint256 outputReceived, uint256 keeperPaid)
    {
        uint256[] memory maxAmounts = new uint256[](feeTokenList.length);
        for (uint256 index; index < maxAmounts.length; index++) {
            maxAmounts[index] = type(uint256).max;
        }
        return _harvest(maxAmounts, strategyData);
    }

    /// @notice As `harvest`, handing over at most `maxAmounts[i]` of fee token `i` (aligned with
    /// `feeTokens()`). Lets keepers work through a backlog larger than the pool's swap depth in
    /// pieces, or skip a token that cannot move with a 0 (its balance is then not even read).
    function harvest(uint256[] calldata maxAmounts, bytes calldata strategyData)
        external
        nonReentrant
        returns (uint256 outputReceived, uint256 keeperPaid)
    {
        return _harvest(maxAmounts, strategyData);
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
        return principalShares;
    }

    function feeTokens() external view returns (address[] memory) {
        return feeTokenList;
    }

    /// @notice Per fee token, what a harvest could hand over: the vault's balance plus what
    /// `collect` would pay it now. The `outputToken` entry is 0; it is streamed directly.
    function harvestable()
        external
        view
        returns (address[] memory tokens, uint256[] memory amounts)
    {
        tokens = feeTokenList;
        amounts = pools.earned(poolId, address(this));
        for (uint256 index; index < tokens.length; index++) {
            if (tokens[index] == outputToken) {
                amounts[index] = 0;
                continue;
            }
            amounts[index] += ERC20(tokens[index]).balanceOf(address(this));
        }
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

    /// @notice Does not go to 0 while a fee token cannot be collected, although `deposit` and
    /// `mint` then revert `CollectFailed` (the vault cannot see that without collecting).
    function maxDeposit(address) external view returns (uint256) {
        if (depositsPaused) return 0;
        uint256 supply = totalSupply();
        if (supply == 0) return 0;
        if (supply >= depositCap) return 0;
        uint256 room = depositCap - supply;
        if (room == type(uint256).max) return type(uint256).max;
        return room.fullMulDiv(totalAssets(), supply);
    }

    /// @notice As `maxDeposit`: stays non-zero while deposits revert `CollectFailed`.
    function maxMint(address) external view returns (uint256) {
        if (depositsPaused) return 0;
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
    }

    /// @dev Deposit path: every fee token must be paid, with all gas, or the deposit reverts.
    /// A best-effort collect here would let a flash depositor take fees stuck behind a blocked
    /// token (spec 2.3).
    function _collectStrict() internal {
        try pools.collect(poolId, feeTokenList) { }
        catch {
            revert CollectFailed();
        }
    }

    /// @dev Withdraw and harvest path: one gas-capped try for every token, then one per token,
    /// so a fee token that reverts or burns gas costs only its cap and never blocks an exit.
    function _collect() internal returns (bool) {
        address[] memory list = feeTokenList;
        if (_tryCollect(list, collectGasAll)) return true;
        address[] memory one = new address[](1);
        for (uint256 index; index < list.length; index++) {
            one[0] = list[index];
            _tryCollect(one, COLLECT_GAS_ONE);
        }
        return false;
    }

    /// @dev Forwards exactly `cap` gas: a caller who starves the call to make it fail (and take
    /// uncollected fees with the shares) gets a revert instead.
    function _tryCollect(address[] memory list, uint256 cap) internal returns (bool) {
        if (gasleft() < cap * 64 / 63 + COLLECT_GAS_MARGIN) revert InsufficientGas();
        try pools.collect{ gas: cap }(poolId, list) {
            return true;
        } catch {
            return false;
        }
    }

    /// @dev Pool-share worth of the tokens handed to the strategy, which must reach
    /// `minHarvestShares`: `sum(amount_i * weight_i / balance_i) * poolSupply`, weights in WAD.
    function _checkHarvestFloor(uint256[] memory amounts) internal view {
        uint256 floor = minHarvestShares;
        if (floor == 0) return;
        uint256[] memory weights = pools.weights(poolId);
        uint256[] memory bals = pools.balances(poolId);
        uint256 poolSupply = pools.totalSupply(poolId);
        uint256 worth;
        for (uint256 index; index < amounts.length; index++) {
            if (amounts[index] == 0) continue;
            if (bals[index] == 0) continue;
            worth += amounts[index].fullMulDiv(weights[index] * poolSupply, bals[index] * 1e18);
        }
        if (worth < floor) revert BelowMinHarvest();
    }

    function _harvest(uint256[] memory maxAmounts, bytes calldata strategyData)
        internal
        returns (uint256 outputReceived, uint256 keeperPaid)
    {
        uint256 supply = totalSupply();
        if (supply <= DEAD_SHARES) revert NotSeeded();
        address[] memory list = feeTokenList;
        if (maxAmounts.length != list.length) revert LengthMismatch();
        _collect();
        _checkpoint();
        uint256[] memory amounts = _harvestAmounts(list, maxAmounts);
        _checkHarvestFloor(amounts);

        for (uint256 index; index < list.length; index++) {
            if (amounts[index] != 0) {
                list[index].safeApproveWithRetry(strategy, amounts[index]);
            }
        }
        uint256 beforeOut = outputToken.balanceOf(address(this));
        IYieldStrategy(strategy).executeHarvest(list, amounts, strategyData);
        for (uint256 index; index < list.length; index++) {
            if (amounts[index] != 0) list[index].safeApprove(strategy, 0);
        }
        uint256 afterOut = outputToken.balanceOf(address(this));
        if (afterOut > beforeOut) outputReceived = afterOut - beforeOut;

        if (outputReceived != 0) {
            keeperPaid = outputReceived * keeperBountyBps / 10_000;
            if (keeperPaid != 0) outputToken.safeTransfer(msg.sender, keeperPaid);
            _bookRewards(supply);
        }
        emit Harvested(msg.sender, amounts, outputReceived, keeperPaid);
    }

    /// @dev `min(balance, maxAmounts[i])` per fee token; always 0 for `outputToken`, which
    /// `_checkpoint` already streams and whose balance backs `reward.owed`.
    function _harvestAmounts(address[] memory list, uint256[] memory maxAmounts)
        internal
        view
        returns (uint256[] memory amounts)
    {
        amounts = new uint256[](list.length);
        bool any;
        for (uint256 index; index < list.length; index++) {
            if (list[index] == outputToken) continue;
            if (maxAmounts[index] == 0) continue;
            // Plain read, all gas: a capped read would show a token with a costly `balanceOf`
            // as 0 for ever and strand its fees. A token whose read fails blocks this harvest
            // only; the keeper skips it with a 0 in `maxAmounts`.
            uint256 held = ERC20(list[index]).balanceOf(address(this));
            uint256 amount = held < maxAmounts[index] ? held : maxAmounts[index];
            amounts[index] = amount;
            if (amount != 0) any = true;
        }
        if (!any) revert NothingToHarvest();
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
