// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { ISzrLiquidity } from "szr/interfaces/ISzrModules.sol";
import { IndexPools } from "szr/index/pools/IndexPools.sol";
import { IndexPoolsAux } from "szr/index/pools/IndexPoolsAux.sol";
import { IIndexPools } from "../../src/interfaces/IIndexPools.sol";

/// @notice 18-decimal test token that can be paused (every transfer reverts) or made to burn
/// all the gas it is given.
contract PoolsToken is ERC20 {
    enum Mode {
        Normal,
        Paused,
        Burn
    }

    Mode public mode;

    error Paused();

    function name() public pure override returns (string memory) {
        return "Pools test token";
    }

    function symbol() public pure override returns (string memory) {
        return "PTT";
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setMode(Mode mode_) external {
        mode = mode_;
    }

    function _beforeTokenTransfer(address, address, uint256) internal view virtual override {
        Mode current = mode;
        if (current == Mode.Paused) revert Paused();
        if (current == Mode.Burn) {
            assembly {
                invalid()
            }
        }
    }
}

/// @notice A `PoolsToken` that can also refuse one address (a blocklist, like USDC's). Kept
/// apart so the plain token's transfer gas, which the vault's collect caps were measured
/// with, does not change.
contract BlockableToken is PoolsToken {
    mapping(address who => bool) public blocked;

    function setBlocked(address who, bool on) external {
        blocked[who] = on;
    }

    function _beforeTokenTransfer(address from, address to, uint256 amount)
        internal
        view
        override
    {
        if (blocked[from]) revert Paused();
        if (blocked[to]) revert Paused();
        super._beforeTokenTransfer(from, to, amount);
    }
}

/// @notice A `PoolsToken` whose transfers cost more, like a real token with checkpoints or
/// hooks: `extraSlots` fresh storage slots written on the first transfer to each receiver, and
/// `extraGas` burned on every transfer. Mints are not charged. Kept apart from `PoolsToken`
/// so the minimal token's gas, which the caps were measured with, does not change.
contract HeavyTransferToken is PoolsToken {
    uint256 public extraSlots;
    uint256 public extraGas;
    mapping(address who => mapping(uint256 index => uint256)) internal pad;

    function setExtra(uint256 slots, uint256 gas) external {
        extraSlots = slots;
        extraGas = gas;
    }

    function _afterTokenTransfer(address from, address to, uint256) internal override {
        if (from == address(0)) return;
        uint256 slots = extraSlots;
        if (slots != 0) {
            if (pad[to][0] == 0) {
                for (uint256 i; i < slots; i++) {
                    pad[to][i] = 1;
                }
            }
        }
        uint256 burn = extraGas;
        if (burn != 0) {
            uint256 stop = gasleft() - burn;
            while (gasleft() > stop) { }
        }
    }
}

/// @notice Wrapped native gas token (WETH / WHYPE shape) for zap native-path tests.
contract PoolsWrappedNative is ERC20 {
    function name() public pure override returns (string memory) {
        return "Wrapped HYPE";
    }

    function symbol() public pure override returns (string memory) {
        return "WHYPE";
    }

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 amount) external {
        _burn(msg.sender, amount);
        SafeTransferLib.safeTransferETH(msg.sender, amount);
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice The only thing `IndexPools` reads from its liquidity module: the manager, which
/// approves hooks. No test here uses hooks.
contract PoolsLiquidityStub {
    address public manager = msg.sender;
}

/// @notice Repo B's own harness for the real `IndexPools` singleton compiled from the sibling
/// SZR repo: deploys `IndexPoolsAux` then `IndexPools`, creates and starts plain pools, and
/// moves the pool with real swaps.
contract PoolsWorld is Test {
    uint256 internal constant FEE = 3e15;
    uint256 internal constant FAR = type(uint256).max;
    uint256 internal constant START_UNITS = 1_000_000e18;
    uint256 internal constant START_SHARES = 1e24;

    IIndexPools internal pools;
    /// The same address as `pools`, typed for the admin calls a vault never makes.
    IndexPoolsAux internal admin;

    function setUp() public virtual {
        pools = _deploySingleton();
        admin = IndexPoolsAux(address(pools));
    }

    /// A fresh singleton with no custodian. Fork tests call it after `createSelectFork`; a
    /// second one stands in for a foreign singleton.
    function _deploySingleton() internal returns (IIndexPools fresh) {
        return _deploySingleton(new address[](0), new address[](0));
    }

    /// A fresh singleton with the given custodians and their initial collectors (zero for
    /// none), as `IndexPools` takes them.
    function _deploySingleton(address[] memory custodians, address[] memory collectors)
        internal
        returns (IIndexPools fresh)
    {
        ISzrLiquidity liquidity = ISzrLiquidity(address(new PoolsLiquidityStub()));
        address protocol = makeAddr("protocol");
        IndexPoolsAux aux = new IndexPoolsAux(liquidity, protocol, custodians);
        fresh = IIndexPools(
            address(new IndexPools(liquidity, protocol, aux, custodians, collectors))
        );
    }

    /// Points `pools` and `admin` at a fresh singleton, for fork tests after `createSelectFork`
    /// (what `setUp` deployed does not exist on the fork).
    function _useFreshSingleton() internal {
        pools = _deploySingleton();
        admin = IndexPoolsAux(address(pools));
    }

    /// Sends `vault` the fee tokens its pool shares would have earned had the old growth
    /// index risen to `growth` (`1 - 1 / growth` of their value), from this contract's
    /// balances. A fee token sent to a vault is harvested like a collected fee (spec 2.4).
    function _payVault(address vault, uint256 id, uint256 growth) internal {
        uint256 fraction = 1e18 - uint256(1e36) / growth;
        address[] memory list = pools.tokens(id);
        uint256[] memory bals = pools.balances(id);
        uint256 held = _share(id).balanceOf(vault);
        uint256 supply = pools.totalSupply(id);
        for (uint256 i; i < list.length; i++) {
            uint256 amount = bals[i] * held / supply * fraction / 1e18;
            SafeTransferLib.safeTransfer(list[i], vault, amount);
        }
    }

    /// Creates and starts a pool on `on` from any tokens this contract already holds (mocks of
    /// any decimals, wrapped native, `deal`-funded live tokens). Sorts the three lists by token
    /// address, as a pool requires. This contract receives the shares.
    function _startPoolOn(
        IIndexPools on,
        address[] memory list,
        uint256[] memory weights,
        uint256[] memory amounts,
        uint256 shares
    ) internal returns (uint256 id) {
        uint256 count = list.length;
        address[] memory sorted = new address[](count);
        uint256[] memory sortedWeights = new uint256[](count);
        uint256[] memory sortedAmounts = new uint256[](count);
        for (uint256 i; i < count; i++) {
            uint256 at = i;
            while (at > 0) {
                if (sorted[at - 1] < list[i]) break;
                sorted[at] = sorted[at - 1];
                sortedWeights[at] = sortedWeights[at - 1];
                sortedAmounts[at] = sortedAmounts[at - 1];
                at--;
            }
            sorted[at] = list[i];
            sortedWeights[at] = weights[i];
            sortedAmounts[at] = amounts[i];
        }
        for (uint256 i; i < count; i++) {
            SafeTransferLib.safeApproveWithRetry(sorted[i], address(on), FAR);
        }
        IndexPoolsAux creator = IndexPoolsAux(address(on));
        id = creator.create("Index", "IDX", sorted, sortedWeights, FEE, address(0));
        creator.start(id, sortedAmounts, shares, FAR);
    }

    /// `count` fresh tokens sorted by address, as a pool requires.
    function _tokens(uint256 count) internal returns (address[] memory list) {
        list = new address[](count);
        for (uint256 i; i < count; i++) {
            address moving = address(new PoolsToken());
            uint256 at = i;
            while (at > 0) {
                if (list[at - 1] < moving) break;
                list[at] = list[at - 1];
                at--;
            }
            list[at] = moving;
        }
    }

    /// `count` fresh `HeavyTransferToken`s sorted by address.
    function _heavyTokens(uint256 count) internal returns (address[] memory list) {
        list = new address[](count);
        for (uint256 i; i < count; i++) {
            address moving = address(new HeavyTransferToken());
            uint256 at = i;
            while (at > 0) {
                if (list[at - 1] < moving) break;
                list[at] = list[at - 1];
                at--;
            }
            list[at] = moving;
        }
    }

    function _setExtra(address[] memory list, uint256 slots, uint256 gas) internal {
        for (uint256 i; i < list.length; i++) {
            HeavyTransferToken(list[i]).setExtra(slots, gas);
        }
    }

    function _equalWeights(uint256 count) internal pure returns (uint256[] memory list) {
        list = new uint256[](count);
        for (uint256 i; i < count; i++) {
            list[i] = 1e18 / count;
        }
    }

    /// Creates and starts a pool with `START_UNITS` of each token; this contract holds every
    /// share but the dead ones and keeps a large balance of each token to trade with.
    function _createPool(address[] memory list, uint256[] memory weights, uint256 fee)
        internal
        returns (uint256 id)
    {
        id = admin.create("Index", "IDX", list, weights, fee, address(0));
        uint256[] memory amounts = new uint256[](list.length);
        for (uint256 i; i < list.length; i++) {
            amounts[i] = START_UNITS;
        }
        _fund(address(this), list, 1e40);
        admin.start(id, amounts, START_SHARES, FAR);
    }

    /// An outer pool of `innerId`'s share and one fresh token, equal weights, started with
    /// 1e23 of each; this contract holds its shares. Its fee tokens are the share, the token,
    /// then the inner pool's tokens.
    function _nestedPool(uint256 innerId) internal returns (uint256 id) {
        address innerShare = admin.pool(innerId).share;
        address[] memory plain = _tokens(1);
        _fund(address(this), plain, 1e40);
        ERC20(innerShare).approve(address(pools), FAR);
        address[] memory list = new address[](2);
        bool shareFirst = innerShare < plain[0];
        list[0] = shareFirst ? innerShare : plain[0];
        list[1] = shareFirst ? plain[0] : innerShare;
        id = admin.create("Outer", "OUT", list, _equalWeights(2), FEE, address(0));
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 1e23;
        amounts[1] = 1e23;
        admin.start(id, amounts, 1e23, FAR);
    }

    function _pool(uint256 count) internal returns (uint256 id) {
        return _createPool(_tokens(count), _equalWeights(count), FEE);
    }

    function _share(uint256 id) internal view returns (ERC20) {
        return ERC20(admin.pool(id).share);
    }

    function _fund(address who, address[] memory list, uint256 amount) internal {
        for (uint256 i; i < list.length; i++) {
            PoolsToken(list[i]).mint(who, amount);
            vm.prank(who);
            PoolsToken(list[i]).approve(address(pools), FAR);
        }
    }

    /// Donates `amount` of every token in `list`, released to holders over 24 hours.
    function _donateAll(uint256 id, address[] memory list, uint256 amount) internal {
        for (uint256 i; i < list.length; i++) {
            admin.donate(id, list[i], amount);
        }
    }

    /// Real swaps round the ring both ways, so every token is paid in and earns fees.
    function _accrueFees(uint256 id) internal {
        uint256 count = pools.tokens(id).length;
        for (uint256 i; i < count; i++) {
            _swapIn(id, i, (i + 1) % count, 100);
        }
        for (uint256 i; i < count; i++) {
            _swapIn(id, (i + 1) % count, i, 100);
        }
    }

    /// One real exact-in swap of `bps` of the pool's `indexIn` balance. Bounded by the
    /// pool's 30% in/out ratios and its 30% outflow floor per window.
    function _skew(uint256 id, uint256 indexIn, uint256 indexOut, uint256 bps)
        internal
        returns (uint256 amountOut)
    {
        return _swapIn(id, indexIn, indexOut, bps);
    }

    function _swapIn(uint256 id, uint256 indexIn, uint256 indexOut, uint256 bps)
        internal
        returns (uint256)
    {
        address[] memory list = pools.tokens(id);
        uint256 amount = pools.balances(id)[indexIn] * bps / 10_000;
        IIndexPools.Step[] memory steps = new IIndexPools.Step[](1);
        steps[0] = IIndexPools.Step({
            id: id,
            tokenIn: list[indexIn],
            tokenOut: list[indexOut],
            amount: amount,
            exactIn: true,
            limit: 0
        });
        (, uint256[] memory amountsOut) = pools.swap(steps, address(this), FAR);
        return amountsOut[0];
    }
}
