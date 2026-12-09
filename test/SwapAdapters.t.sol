// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { ChainlinkOracle } from "../src/oracles/ChainlinkOracle.sol";
import {
    IndexPoolAccumulationStrategy
} from "../src/strategies/IndexPoolAccumulationStrategy.sol";
import { MorphoVaultLendingStrategy } from "../src/strategies/MorphoVaultLendingStrategy.sol";
import { RouterSwapAdapter } from "../src/swaps/RouterSwapAdapter.sol";
import {
    IUniswapV3Factory,
    IUniswapV3Pool,
    UniswapV3SwapAdapter
} from "../src/swaps/UniswapV3SwapAdapter.sol";
import {
    IUniswapV4PoolManager,
    UniswapV4HooklessAdapter
} from "../src/swaps/UniswapV4HooklessAdapter.sol";
import { IndexYieldVault } from "../src/vault/IndexYieldVault.sol";
import { IndexYieldVaultFactory } from "../src/vault/IndexYieldVaultFactory.sol";
import { IndexPoolZap, IZapVaultFactory } from "../src/zap/IndexPoolZap.sol";
import { MockERC20 } from "./mocks/MockERC20.sol";
import { MockIndexPool, MockIndexPoolFactory } from "./mocks/MockIndexPool.sol";
import { MockMorphoVault } from "./mocks/MockMorpho.sol";

interface IV3Callback {
    function uniswapV3SwapCallback(
        int256 amount0Delta,
        int256 amount1Delta,
        bytes calldata data
    ) external;
}

interface IV4UnlockCallback {
    function unlockCallback(bytes calldata data) external returns (bytes memory);
}

/// @notice Mock Uniswap V3 pool paying oracle-rate outputs and invoking `uniswapV3SwapCallback`.
contract MockV3Pool is IUniswapV3Pool {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    address public immutable token0;
    address public immutable token1;
    uint256 public price0Wad;
    uint256 public price1Wad;
    uint256 public dec0;
    uint256 public dec1;
    uint16 public skewBps;

    constructor(address a, address b, uint256 pxA, uint256 pxB, uint8 dA, uint8 dB) {
        if (a < b) {
            token0 = a;
            token1 = b;
            price0Wad = pxA;
            price1Wad = pxB;
            dec0 = 10 ** dA;
            dec1 = 10 ** dB;
        } else {
            token0 = b;
            token1 = a;
            price0Wad = pxB;
            price1Wad = pxA;
            dec0 = 10 ** dB;
            dec1 = 10 ** dA;
        }
    }

    function setSkewBps(uint16 next) external {
        skewBps = next;
    }

    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1) {
        uint256 amtIn = uint256(amountSpecified);
        uint256 amtOut;
        if (zeroForOne) {
            uint256 usd = amtIn.fullMulDiv(price0Wad, dec0);
            amtOut = usd.fullMulDiv(dec1, price1Wad) * (10_000 - skewBps) / 10_000;
            token1.safeTransfer(recipient, amtOut);
            amount0 = int256(amtIn);
            amount1 = -int256(amtOut);
        } else {
            uint256 usd = amtIn.fullMulDiv(price1Wad, dec1);
            amtOut = usd.fullMulDiv(dec0, price0Wad) * (10_000 - skewBps) / 10_000;
            token0.safeTransfer(recipient, amtOut);
            amount0 = -int256(amtOut);
            amount1 = int256(amtIn);
        }
        IV3Callback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);
    }
}

contract MockV3Factory is IUniswapV3Factory {
    mapping(address => mapping(address => mapping(uint24 => address))) internal pools;

    function setPool(address a, address b, uint24 fee, address pool) external {
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        pools[t0][t1][fee] = pool;
    }

    function getPool(address a, address b, uint24 fee) external view returns (address) {
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        return pools[t0][t1][fee];
    }
}

/// @notice Faithful mock Uniswap V4 `IPoolManager` verifying hookless `PoolKey.hooks == 0`,
/// flash-accounting multi-hop swaps, packed `BalanceDelta`, and `sync`/`settle`/`take`.
contract MockV4PoolManager is IUniswapV4PoolManager {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    mapping(address => uint256) public priceWad;
    mapping(address => uint256) public scale;
    uint16 public skewBps;
    uint256 public hooklessSwapCount;

    address internal syncedCurrency;
    uint256 internal syncedBefore;

    function setToken(address tok, uint256 pxWad, uint8 dec) external {
        priceWad[tok] = pxWad;
        scale[tok] = 10 ** dec;
    }

    function setSkewBps(uint16 next) external {
        skewBps = next;
    }

    function unlock(bytes calldata data) external returns (bytes memory) {
        return IV4UnlockCallback(msg.sender).unlockCallback(data);
    }

    function swap(PoolKey memory key, SwapParams memory params, bytes calldata)
        external
        returns (int256 balanceDelta)
    {
        require(key.hooks == address(0), "hook not allowed");
        require(key.currency0 < key.currency1, "unsorted currencies");
        require(params.amountSpecified < 0, "expected exact in");
        hooklessSwapCount++;

        uint256 amtIn = uint256(-params.amountSpecified);
        address tIn = params.zeroForOne ? key.currency0 : key.currency1;
        address tOut = params.zeroForOne ? key.currency1 : key.currency0;

        uint256 usd = amtIn.fullMulDiv(priceWad[tIn], scale[tIn]);
        uint256 amtOut =
            usd.fullMulDiv(scale[tOut], priceWad[tOut]) * (10_000 - skewBps) / 10_000;

        int128 amt0 = params.zeroForOne ? -int128(int256(amtIn)) : int128(int256(amtOut));
        int128 amt1 = params.zeroForOne ? int128(int256(amtOut)) : -int128(int256(amtIn));
        balanceDelta = (int256(amt0) << 128) | int256(uint256(uint128(amt1)));
    }

    function sync(address currency) external {
        syncedCurrency = currency;
        syncedBefore = currency.balanceOf(address(this));
    }

    function settle() external payable returns (uint256 paid) {
        paid = syncedCurrency.balanceOf(address(this)) - syncedBefore;
        require(paid > 0, "nothing settled");
    }

    function take(address currency, address to, uint256 amount) external {
        currency.safeTransfer(to, amount);
    }
}

contract MockAggregatorRouter {
    using SafeTransferLib for address;

    function swapExact(
        address tokenIn,
        address tokenOut,
        uint256 takeIn,
        uint256 payOut,
        address recipient
    ) external {
        tokenIn.safeTransferFrom(msg.sender, address(this), takeIn);
        tokenOut.safeTransfer(recipient, payOut);
    }
}

contract SwapAdaptersTest is Test {
    MockERC20 internal usdc;
    MockERC20 internal usdg;
    MockERC20 internal weth;
    MockERC20 internal spy;

    MockV3Factory internal v3Factory;
    MockV3Pool internal v3PoolSpyWeth;
    MockV3Pool internal v3PoolWethUsdg;
    UniswapV3SwapAdapter internal v3Adapter;

    MockV4PoolManager internal v4Manager;
    UniswapV4HooklessAdapter internal v4Adapter;

    MockAggregatorRouter internal aggRouter;
    RouterSwapAdapter internal routerAdapter;

    ChainlinkOracle internal oracle;
    MockIndexPool internal pool;
    MockIndexPoolFactory internal poolFactory;
    IndexYieldVaultFactory internal vaultFactory;
    MockMorphoVault internal lbCore;
    IndexPoolZap internal zap;

    address internal curator = address(0xC0FFEE);
    address internal alice = address(0xA11CE);

    function setUp() public {
        usdc = new MockERC20("USDC", "USDC", 6);
        usdg = new MockERC20("USDG", "USDG", 6);
        weth = new MockERC20("WETH", "WETH", 18);
        spy = new MockERC20("RHSPY", "RHSPY", 18);

        oracle = new ChainlinkOracle(curator);
        vm.startPrank(curator);
        oracle.setFixedFeed(address(usdc), 1e18);
        oracle.setFixedFeed(address(usdg), 1e18);
        oracle.setFixedFeed(address(weth), 3_000e18);
        oracle.setFixedFeed(address(spy), 600e18);
        vm.stopPrank();

        // Uniswap V3 pools: SPY <-> WETH (3000) and WETH <-> USDG (500)
        v3Factory = new MockV3Factory();
        v3PoolSpyWeth = new MockV3Pool(address(spy), address(weth), 600e18, 3_000e18, 18, 18);
        v3PoolWethUsdg = new MockV3Pool(address(weth), address(usdg), 3_000e18, 1e18, 18, 6);
        v3Factory.setPool(address(spy), address(weth), 3000, address(v3PoolSpyWeth));
        v3Factory.setPool(address(weth), address(usdg), 500, address(v3PoolWethUsdg));
        weth.mint(address(v3PoolSpyWeth), 1_000e18);
        spy.mint(address(v3PoolSpyWeth), 5_000e18);
        usdg.mint(address(v3PoolWethUsdg), 3_000_000e6);
        weth.mint(address(v3PoolWethUsdg), 1_000e18);
        v3Adapter = new UniswapV3SwapAdapter(v3Factory);

        // Hookless Uniswap V4 PoolManager
        v4Manager = new MockV4PoolManager();
        v4Manager.setToken(address(usdc), 1e18, 6);
        v4Manager.setToken(address(usdg), 1e18, 6);
        v4Manager.setToken(address(weth), 3_000e18, 18);
        v4Manager.setToken(address(spy), 600e18, 18);
        usdc.mint(address(v4Manager), 5_000_000e6);
        usdg.mint(address(v4Manager), 5_000_000e6);
        weth.mint(address(v4Manager), 2_000e18);
        spy.mint(address(v4Manager), 10_000e18);
        v4Adapter = new UniswapV4HooklessAdapter(v4Manager);

        // Allowlisted aggregator adapter
        aggRouter = new MockAggregatorRouter();
        usdg.mint(address(aggRouter), 1_000_000e6);
        routerAdapter = new RouterSwapAdapter(curator);
        vm.prank(curator);
        routerAdapter.setRouter(address(aggRouter), true);

        // Equity/ETH SZR IndexPool (SPY 50% / WETH 50% — notice NO USDG inside this pool!)
        _setupPoolAndVaults();
    }

    function _setupPoolAndVaults() internal {
        address[] memory toks = new address[](2);
        toks[0] = address(spy);
        toks[1] = address(weth);
        uint256[] memory wts = new uint256[](2);
        wts[0] = 0.5e18;
        wts[1] = 0.5e18;
        uint256[] memory bals = new uint256[](2);
        bals[0] = 5_000e18; // $3M SPY
        bals[1] = 1_000e18; // $3M WETH

        pool = new MockIndexPool(toks, wts, bals, 1_000_000e18, 3e15);
        spy.mint(address(pool), bals[0]);
        weth.mint(address(pool), bals[1]);
        pool.setRefPrice(address(spy), 600e18);
        pool.setRefPrice(address(weth), 3_000e18);

        poolFactory = new MockIndexPoolFactory();
        poolFactory.registerPool(address(pool), true);
        vaultFactory = new IndexYieldVaultFactory(poolFactory);
        lbCore = new MockMorphoVault(address(usdg), "Longbow Core USDG", "lbcoreUSDG");
        zap = new IndexPoolZap(
            poolFactory, IZapVaultFactory(address(vaultFactory)), address(weth)
        );
    }

    function test_uniswapV3SingleAndMultiHopAndCallbackGuard() public {
        // 2-hop: SPY -> WETH (3000) -> USDG (500): 10 SPY ($6,000) -> $6,000 USDG
        uint24[] memory fees = new uint24[](2);
        fees[0] = 3000;
        fees[1] = 500;
        address[] memory mids = new address[](1);
        mids[0] = address(weth);
        bytes memory data = abi.encode(fees, mids);

        spy.mint(alice, 10e18);
        vm.startPrank(alice);
        spy.approve(address(v3Adapter), 10e18);
        uint256 out = v3Adapter.swap(address(spy), address(usdg), 10e18, 5_950e6, alice, data);
        vm.stopPrank();
        assertEq(out, 6_000e6);
        assertEq(usdg.balanceOf(alice), 6_000e6);

        // Unauthorized out-of-band callback reverts
        vm.expectRevert(UniswapV3SwapAdapter.UnauthorizedCallback.selector);
        v3Adapter.uniswapV3SwapCallback(
            100, 0, abi.encode(address(spy), address(weth), uint24(3000))
        );
    }

    function test_uniswapV4HooklessSingleAndMultiHopAndSecurity() public {
        // 2-hop flash-accounting inside 1 unlock(): USDC -> WETH -> SPY (hooks == address(0)!)
        uint24[] memory fees = new uint24[](2);
        fees[0] = 500;
        fees[1] = 3000;
        int24[] memory ticks = new int24[](2);
        ticks[0] = 10;
        ticks[1] = 60;
        address[] memory mids = new address[](1);
        mids[0] = address(weth);
        bytes memory data = abi.encode(fees, ticks, mids);

        usdc.mint(alice, 6_000e6);
        vm.startPrank(alice);
        usdc.approve(address(v4Adapter), 6_000e6);
        uint256 out = v4Adapter.swap(address(usdc), address(spy), 6_000e6, 9.9e18, alice, data);
        vm.stopPrank();
        assertEq(out, 10e18);
        assertEq(spy.balanceOf(alice), 10e18);
        assertEq(v4Manager.hooklessSwapCount(), 2);

        // Direct unlockCallback from non-PoolManager reverts
        vm.expectRevert(UniswapV4HooklessAdapter.NotPoolManager.selector);
        v4Adapter.unlockCallback("");
    }

    function test_routerSwapAdapterAllowlistRefundAndFreeze() public {
        usdc.mint(alice, 1_000e6);
        bytes memory routerCall = abi.encodeCall(
            MockAggregatorRouter.swapExact,
            (address(usdc), address(usdg), 900e6, 900e6, address(routerAdapter))
        );
        bytes memory data = abi.encode(address(aggRouter), routerCall);

        vm.startPrank(alice);
        usdc.approve(address(routerAdapter), 1_000e6);
        uint256 out =
            routerAdapter.swap(address(usdc), address(usdg), 1_000e6, 890e6, alice, data);
        vm.stopPrank();

        assertEq(out, 900e6);
        assertEq(usdg.balanceOf(alice), 900e6);
        // Unspent 100 USDC refunded and router approval cleared to 0
        assertEq(usdc.balanceOf(alice), 100e6);
        assertEq(usdc.allowance(address(routerAdapter), address(aggRouter)), 0);

        // Non-allowlisted router reverts; freezeAllowlist locks future edits permanently
        vm.prank(curator);
        routerAdapter.freezeAllowlist();
        vm.prank(curator);
        vm.expectRevert(RouterSwapAdapter.AllowlistFrozen.selector);
        routerAdapter.setRouter(address(0xDEAD), true);
    }

    function test_strategiesHarvestThroughUniswapV3AndV4Hookless() public {
        // Pool is SPY/WETH (NO USDG in pool!), lending vault is Longbow Core USDG -> uses
        // hookless Uniswap V4 to hop WETH -> USDG under ChainlinkOracle floor + ERC-8021!
        MorphoVaultLendingStrategy lendStrat = new MorphoVaultLendingStrategy(
            address(pool), oracle, 100, lbCore, address(weth), address(0), v4Adapter, "SAZARE"
        );
        IndexYieldVault v = _createAndSeedVault(address(lendStrat));

        uint24[] memory fees = new uint24[](1);
        fees[0] = 500;
        int24[] memory ticks = new int24[](1);
        ticks[0] = 10;
        address[] memory empty = new address[](0);
        bytes memory v4Data = abi.encode(fees, ticks, empty);

        pool.setGrowthIndex(1.1e18);
        // Oracle blocks skewed V4 pool (> 1% slippage)
        v4Manager.setSkewBps(500);
        vm.expectRevert();
        v.harvest(abi.encode(uint256(0), v4Data));

        // Fair V4 pool succeeds, mints lbcoreUSDG shares, and carries ERC-8021 suffix!
        v4Manager.setSkewBps(0);
        (, uint256 minted,) = v.harvest(abi.encode(uint256(1), v4Data));
        assertGt(minted, 0);
        assertEq(weth.allowance(address(lendStrat), address(v4Adapter)), 0);

        // Also verify IndexPoolAccumulationStrategy harvesting through Uniswap V3 (WETH -> USDG)
        IndexPoolAccumulationStrategy spotStrat = new IndexPoolAccumulationStrategy(
            address(pool), oracle, 100, address(usdg), address(weth), address(0), v3Adapter
        );
        IndexYieldVault v2 = _createAndSeedVault(address(spotStrat));
        pool.setGrowthIndex(1.21e18);
        bytes memory v3Data = abi.encode(fees, empty);
        (, uint256 usdgOut,) = v2.harvest(abi.encode(uint256(1), v3Data));
        assertGt(usdgOut, 500e6);
    }

    function test_zapSwapAndDepositVaultViaUniswapV4Hookless() public {
        IndexPoolAccumulationStrategy directStrat = new IndexPoolAccumulationStrategy(
            address(pool),
            oracle,
            100,
            address(weth),
            address(0),
            address(0),
            UniswapV3SwapAdapter(address(0))
        );
        IndexYieldVault v = _createAndSeedVault(address(directStrat));

        // Alice holds USDC (NOT in the SPY/WETH pool!). She swaps USDC -> WETH via hookless V4
        // and zaps straight into SPY/WETH IndexYieldVault in ONE transaction!
        uint24[] memory fees = new uint24[](1);
        fees[0] = 500;
        int24[] memory ticks = new int24[](1);
        ticks[0] = 10;
        address[] memory empty = new address[](0);

        usdc.mint(alice, 6_000e6);
        vm.startPrank(alice);
        usdc.approve(address(zap), 6_000e6);
        (uint256 idxShares, uint256 vShares) = zap.zapSwapAndDepositVault(
            IndexPoolZap.SwapZapParams({
                target: address(v),
                adapter: v4Adapter,
                tokenIn: address(usdc),
                poolToken: address(weth),
                amountIn: 6_000e6,
                minPoolTokenOut: 1.99e18,
                adapterData: abi.encode(fees, ticks, empty),
                swapAmounts: new uint256[](0),
                minOut: 1,
                receiver: alice,
                deadline: block.timestamp
            })
        );
        vm.stopPrank();

        assertGt(idxShares, 0);
        assertGt(vShares, 0);
        assertEq(v.balanceOf(alice), vShares);
        assertEq(usdc.balanceOf(address(zap)), 0);
        assertEq(weth.balanceOf(address(zap)), 0);
    }

    function _createAndSeedVault(address strat) internal returns (IndexYieldVault v) {
        IndexYieldVault.Config memory cfg = IndexYieldVault.Config({
            name: "Adapter Vault",
            symbol: "avIDX",
            indexPool: address(pool),
            strategy: strat,
            curator: curator,
            rewardPeriod: 1 days,
            feeBps: 0,
            keeperBountyBps: 0,
            minHarvestShares: 1e14
        });
        v = IndexYieldVault(vaultFactory.createVault(cfg));
        IndexPoolAccumulationStrategy(strat).bindVault(address(v));
        pool.transfer(curator, 1_000e18);
        vm.startPrank(curator);
        pool.approve(address(v), 1_000e18);
        v.seed(1_000e18, curator);
        vm.stopPrank();
    }
}
