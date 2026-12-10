// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { CoreWriterLib } from "../src/elysium/CoreWriterLib.sol";
import { ISwapAdapter } from "../src/interfaces/ISwapAdapter.sol";
import { HyperCoreOracle } from "../src/elysium/HyperCoreOracle.sol";
import { HyperCorePrecompiles } from "../src/elysium/HyperCorePrecompiles.sol";
import { BaseAccumulationStrategy } from "../src/strategies/BaseAccumulationStrategy.sol";
import {
    CoreWriterAccumulationStrategy
} from "../src/strategies/CoreWriterAccumulationStrategy.sol";
import {
    IndexPoolAccumulationStrategy
} from "../src/strategies/IndexPoolAccumulationStrategy.sol";
import { IndexYieldVault } from "../src/vault/IndexYieldVault.sol";
import { IndexYieldVaultFactory } from "../src/vault/IndexYieldVaultFactory.sol";
import { MockERC20 } from "./mocks/MockERC20.sol";
import {
    MockBboPrecompile,
    MockCoreWriter,
    MockDelegatorSummaryPrecompile,
    MockL1BlockPrecompile,
    MockSpotBalancePrecompile,
    MockUint64Precompile,
    MockVaultEquityPrecompile,
    MockWithdrawablePrecompile
} from "./mocks/MockHyperCorePrecompiles.sol";
import { StrategyWorld } from "./utils/StrategyWorld.sol";

contract StrategiesTest is StrategyWorld {
    MockERC20 internal usdc;
    MockERC20 internal whype;
    MockERC20 internal ubtc;
    MockERC20 internal kntq;

    uint256 internal mainPoolId;
    uint256 internal kntqPoolId;
    ERC20 internal mainPool;
    ERC20 internal kntqPool;
    IndexYieldVaultFactory internal vaultFactory;
    HyperCoreOracle internal oracle;

    address internal oracleAdmin = address(0xAD11);
    address internal curator = address(0xC0FFEE);
    address internal alice = address(0xA11CE);
    address internal keeper = address(0xBEEF);
    address internal bridgeAddr = address(0x2222222222222222222222222222222222222222);
    address internal hlpVault = address(0x1111111111111111111111111111111111111111);
    address internal validator = address(0x7777777777777777777777777777777777777777);

    // Sandwich skews (bps of the pool's USDC) measured against the 1% floor: the harvest's
    // shortfall to the oracle is 37 bps unskewed, 61 bps at 15 and 131 bps at 60.
    uint256 internal constant SKEW_INSIDE_BPS = 15;
    uint256 internal constant SKEW_OUTSIDE_BPS = 60;

    function setUp() public virtual override {
        super.setUp();
        _etchPrecompiles();
        _deployTokensAndOracle();
        _deployPools();
    }

    function _etchPrecompiles() internal {
        vm.etch(
            HyperCorePrecompiles.SPOT_BALANCE, address(new MockSpotBalancePrecompile()).code
        );
        vm.etch(
            HyperCorePrecompiles.VAULT_EQUITY, address(new MockVaultEquityPrecompile()).code
        );
        vm.etch(
            HyperCorePrecompiles.DELEGATOR_SUMMARY,
            address(new MockDelegatorSummaryPrecompile()).code
        );
        vm.etch(
            HyperCorePrecompiles.WITHDRAWABLE, address(new MockWithdrawablePrecompile()).code
        );
        vm.etch(HyperCorePrecompiles.MARK_PX, address(new MockUint64Precompile()).code);
        vm.etch(HyperCorePrecompiles.ORACLE_PX, address(new MockUint64Precompile()).code);
        vm.etch(HyperCorePrecompiles.SPOT_PX, address(new MockUint64Precompile()).code);
        vm.etch(HyperCorePrecompiles.L1_BLOCK_NUMBER, address(new MockL1BlockPrecompile()).code);
        vm.etch(HyperCorePrecompiles.BBO, address(new MockBboPrecompile()).code);
        vm.etch(CoreWriterLib.CORE_WRITER, address(new MockCoreWriter()).code);
        MockL1BlockPrecompile(HyperCorePrecompiles.L1_BLOCK_NUMBER).setBlockNum(100);
    }

    function _deployTokensAndOracle() internal {
        usdc = new MockERC20("USDC", "USDC", 6);
        whype = new MockERC20("WHYPE", "WHYPE", 18);
        ubtc = new MockERC20("UBTC", "UBTC", 8);
        kntq = new MockERC20("KNTQ", "KNTQ", 18);

        oracle =
            new HyperCoreOracle(oracleAdmin, address(0), address(0), address(0), address(0));
        vm.startPrank(oracleAdmin);
        oracle.setFixedFeed(address(usdc), 1e18);
        oracle.setFeed(address(whype), HyperCoreOracle.FeedKind.SPOT_PX, 107, 6, 0);
        oracle.setFeed(address(ubtc), HyperCoreOracle.FeedKind.ORACLE_PX, 0, 1, 0);
        oracle.setFeed(address(kntq), HyperCoreOracle.FeedKind.SPOT_PX, 200, 6, 0);
        vm.stopPrank();

        // WHYPE = $50, UBTC = $100,000, KNTQ = $2
        MockUint64Precompile(HyperCorePrecompiles.SPOT_PX).setPrice(107, 50_000_000);
        MockUint64Precompile(HyperCorePrecompiles.ORACLE_PX).setPrice(0, 1_000_000);
        MockUint64Precompile(HyperCorePrecompiles.SPOT_PX).setPrice(200, 2_000_000);
    }

    function _deployPools() internal {
        address[] memory toks = new address[](3);
        toks[0] = address(usdc);
        toks[1] = address(whype);
        toks[2] = address(ubtc);
        uint256[] memory wts = new uint256[](3);
        wts[0] = 0.4e18;
        wts[1] = 0.4e18;
        wts[2] = 0.2e18;
        uint256[] memory bals = new uint256[](3);
        bals[0] = 4_000_000e6; // $4M USDC
        bals[1] = 80_000e18; // $4M WHYPE
        bals[2] = 20e8; // $2M UBTC
        (mainPoolId, mainPool) = _createCustomPool(toks, wts, bals, 12_000e18, FEE);

        address[] memory kToks = new address[](2);
        kToks[0] = address(usdc);
        kToks[1] = address(kntq);
        uint256[] memory kWts = new uint256[](2);
        kWts[0] = 0.5e18;
        kWts[1] = 0.5e18;
        uint256[] memory kBals = new uint256[](2);
        kBals[0] = 2_000_000e6;
        kBals[1] = 1_000_000e18;
        (kntqPoolId, kntqPool) = _createCustomPool(kToks, kWts, kBals, 1_000_000e18, FEE);

        vaultFactory = new IndexYieldVaultFactory(pools);

        mainPool.transfer(curator, 1_000e18);
        mainPool.transfer(alice, 9_000e18);
    }

    function _accrueMainYield() internal {
        _accruePoolFees(mainPoolId, 2, 1_500);
    }

    function _seedVault(address strat) internal returns (IndexYieldVault v) {
        IndexYieldVault.Config memory cfg = IndexYieldVault.Config({
            name: "Strat Vault",
            symbol: "svIDX",
            indexPool: address(mainPool),
            strategy: strat,
            curator: curator,
            rewardPeriod: 1 days,
            feeBps: 500,
            keeperBountyBps: 50,
            minHarvestShares: 1e15
        });
        v = IndexYieldVault(vaultFactory.createVault(cfg));
        BaseAccumulationStrategy(strat).bindVault(address(v));

        vm.startPrank(curator);
        mainPool.approve(address(v), 1_000e18);
        v.seed(1_000e18, curator);
        vm.stopPrank();

        vm.startPrank(alice);
        mainPool.approve(address(v), 9_000e18);
        v.deposit(9_000e18, alice);
        vm.stopPrank();
    }

    function test_indexPoolStrategyDirectAccumulation() public {
        IndexPoolAccumulationStrategy strat = new IndexPoolAccumulationStrategy(
            address(mainPool),
            oracle,
            100,
            address(whype),
            address(0),
            address(0),
            ISwapAdapter(address(0)),
            ""
        );
        IndexYieldVault v = _seedVault(address(strat));

        // Real swaps accrue ~$10k of USDC/WHYPE/UBTC fees; WHYPE fees stream directly and
        // USDC+UBTC fees are swapped to WHYPE on the singleton pool.
        _accrueMainYield();
        uint256 whypeFee = _earnedToken(mainPoolId, address(v), address(whype));
        assertGt(whypeFee, 0);

        vm.prank(keeper);
        (uint256 outReceived, uint256 keeperPaid) = v.harvest("");

        assertGt(outReceived + whypeFee, 180e18);
        assertEq(keeperPaid, outReceived * 50 / 10_000);
        assertEq(whype.allowance(address(strat), address(pools)), 0);
        assertEq(usdc.allowance(address(strat), address(pools)), 0);
        assertEq(ubtc.allowance(address(strat), address(pools)), 0);
        assertEq(usdc.allowance(address(v), address(strat)), 0);
        assertEq(ubtc.allowance(address(v), address(strat)), 0);

        vm.warp(block.timestamp + 1 days);
        vm.prank(alice);
        uint256 claimed = v.claim();
        assertGt(claimed, 150e18);
        assertEq(whype.balanceOf(alice), claimed);
    }

    function test_indexPoolStrategyTwoHopExternalTarget() public {
        IndexPoolAccumulationStrategy strat = new IndexPoolAccumulationStrategy(
            address(mainPool),
            oracle,
            150,
            address(kntq),
            address(usdc),
            address(kntqPool),
            ISwapAdapter(address(0)),
            ""
        );
        IndexYieldVault v = _seedVault(address(strat));

        _accrueMainYield();
        vm.prank(keeper);
        (uint256 kntqOut,) = v.harvest("");

        // ~$10k basket / $2 per KNTQ ~= 5,000 KNTQ minus ~0.6% two-hop fees
        assertGt(kntqOut, 4_500e18);
        assertEq(usdc.allowance(address(strat), address(pools)), 0);
    }

    function test_indexPoolStrategyBlocksKeeperSandwichViaHyperCoreOracle() public {
        IndexPoolAccumulationStrategy strat = new IndexPoolAccumulationStrategy(
            address(mainPool),
            oracle,
            100,
            address(whype),
            address(0),
            address(0),
            ISwapAdapter(address(0)),
            ""
        );
        IndexYieldVault v = _seedVault(address(strat));
        _accrueMainYield();
        uint256 fair = vm.snapshotState();

        // A real USDC -> WHYPE swap that leaves the harvest just inside the 1% floor clears.
        _skewPool(mainPoolId, address(usdc), address(whype), SKEW_INSIDE_BPS);
        (uint256 actual, uint256 minimum, uint256 shortfall) =
            _harvestSwapQuote(v, mainPoolId, address(whype), 100);
        assertGe(shortfall, 50, "inside: >= 0.5x the limit");
        assertLe(shortfall, 80, "inside: <= 0.8x the limit");
        vm.prank(keeper);
        (uint256 out,) = v.harvest("");
        assertEq(out, actual);
        assertGe(out, minimum);

        // A sandwich pushing it just past the floor is refused at the exact oracle minimum.
        vm.revertToState(fair);
        _skewPool(mainPoolId, address(usdc), address(whype), SKEW_OUTSIDE_BPS);
        (actual, minimum, shortfall) = _harvestSwapQuote(v, mainPoolId, address(whype), 100);
        assertGe(shortfall, 120, "outside: >= 1.2x the limit");
        assertLe(shortfall, 150, "outside: <= 1.5x the limit");
        vm.prank(keeper);
        vm.expectRevert(
            abi.encodeWithSelector(
                BaseAccumulationStrategy.OracleSlippage.selector, actual, minimum
            )
        );
        v.harvest("");
    }

    /// @dev Replays the harvest's basket swaps into `target` on a snapshot: what the strategy
    /// receives, the oracle floor it is held to, and its shortfall against the oracle in bps.
    function _harvestSwapQuote(IndexYieldVault v, uint256 id, address target, uint256 slipBps)
        internal
        returns (uint256 actual, uint256 minimum, uint256 shortfallBps)
    {
        (address[] memory list, uint256[] memory amounts) = v.harvestable();
        uint256 usd;
        uint256 snap = vm.snapshotState();
        for (uint256 i; i < list.length; i++) {
            if (list[i] == target) continue;
            if (amounts[i] == 0) continue;
            usd += oracle.valueUsd(list[i], amounts[i]);
            actual += _swapOnPool(id, list[i], target, amounts[i]);
        }
        vm.revertToState(snap);
        uint256 expected = usd * 10 ** MockERC20(target).decimals() / oracle.priceUsd(target);
        minimum = expected * (10_000 - slipBps) / 10_000;
        shortfallBps = 10_000 - actual * 10_000 / expected;
    }

    function test_coreWriterSpotOrderModeAndRetryAndRedeem() public {
        CoreWriterAccumulationStrategy strat =
            _deployCoreStrat(CoreWriterAccumulationStrategy.CoreMode.SPOT_ORDER);
        IndexYieldVault v = _seedVault(address(strat));

        _accrueMainYield();
        vm.prank(keeper);
        (uint256 receiptsMinted,) = v.harvest("");

        // Verify funding USDC was transferred to bridge address
        assertGt(usdc.balanceOf(bridgeAddr), 9_000e6);
        assertGt(receiptsMinted, 9_000e18);

        // Verify CoreWriter Action 1 (Limit Order, IOC) was dispatched
        MockCoreWriter writer = MockCoreWriter(CoreWriterLib.CORE_WRITER);
        assertEq(writer.actionCount(), 1);
        _assertSpotOrderAction(writer.actionAt(0), address(strat));

        // Simulate unfilled quote remaining on HyperCore -> permissionless retrySpotOrder(),
        // but only once the first order has had time to settle
        MockSpotBalancePrecompile(HyperCorePrecompiles.SPOT_BALANCE)
            .setSpotBalance(address(strat), 0, 5_000e8, 0, 0);
        vm.expectRevert(CoreWriterAccumulationStrategy.OrderInFlight.selector);
        strat.retrySpotOrder();
        MockL1BlockPrecompile(HyperCorePrecompiles.L1_BLOCK_NUMBER).setBlockNum(111);
        (uint64 retryPx, uint64 retrySz) = strat.retrySpotOrder();
        assertEq(retryPx, 50_50000000);
        assertGt(retrySz, 98e8);
        assertEq(writer.actionCount(), 2);

        // Alice claims streamed receipt tokens and redeems once settlement arrives on EVM
        vm.warp(block.timestamp + 1 days);
        vm.prank(alice);
        uint256 aliceReceipts = v.claim();
        assertGt(aliceReceipts, 0);

        // Curator requests HyperCore spotSend unwind
        vm.prank(curator);
        strat.bridgeToEvm(100e8);
        assertEq(writer.actionAt(2).actionId, CoreWriterLib.ACTION_SPOT_SEND);

        // Bridged WHYPE arrives in strategy -> Alice redeems receipts pro-rata
        whype.mint(address(strat), 180e18);
        // While $5,000 is still on HyperCore her receipts are worth more than has bridged
        // back; a full burn for a partial payout is refused rather than shortchanged.
        vm.prank(alice);
        vm.expectPartialRevert(CoreWriterAccumulationStrategy.InsufficientSettlement.selector);
        strat.redeemReceipts(aliceReceipts, alice);

        // Once the whole position is back on the EVM the same burn pays her full share
        MockSpotBalancePrecompile(HyperCorePrecompiles.SPOT_BALANCE)
            .setSpotBalance(address(strat), 0, 0, 0, 0);
        vm.prank(alice);
        uint256 whypePaid = strat.redeemReceipts(aliceReceipts, alice);
        assertGt(whypePaid, 150e18);
        assertEq(whype.balanceOf(alice), whypePaid);
    }

    function _assertSpotOrderAction(
        MockCoreWriter.RecordedAction memory act,
        address expectedSender
    ) internal pure {
        assertEq(act.sender, expectedSender);
        assertEq(act.version, 1);
        assertEq(act.actionId, CoreWriterLib.ACTION_LIMIT_ORDER);
        (
            uint32 asset,
            bool isBuy,
            uint64 limitPx,
            uint64 sz,
            bool reduceOnly,
            uint8 tif,
            uint128 cloid
        ) = abi.decode(act.payload, (uint32, bool, uint64, uint64, bool, uint8, uint128));
        assertEq(asset, 10_107);
        assertTrue(isBuy);
        assertEq(limitPx, 50_50000000);
        assertGt(sz, 178e8);
        assertFalse(reduceOnly);
        assertEq(tif, CoreWriterLib.TIF_IOC);
        assertEq(cloid, 1);
    }

    function test_coreWriterVaultDepositModeAndSecondHarvestPricing() public {
        CoreWriterAccumulationStrategy strat =
            _deployCoreStrat(CoreWriterAccumulationStrategy.CoreMode.VAULT_DEPOSIT);
        IndexYieldVault v = _seedVault(address(strat));

        // Harvest #1 at L1 block 100
        _accrueMainYield();
        vm.prank(keeper);
        (uint256 receipts1,) = v.harvest("");

        MockCoreWriter writer = MockCoreWriter(CoreWriterLib.CORE_WRITER);
        // Bridged USDC lands in spot: class transfer to perp first, then the vault deposit
        assertEq(writer.actionCount(), 2);
        assertEq(writer.actionAt(0).actionId, CoreWriterLib.ACTION_USD_CLASS_TRANSFER);
        MockCoreWriter.RecordedAction memory act1 = writer.actionAt(1);
        assertEq(act1.actionId, CoreWriterLib.ACTION_VAULT_TRANSFER);
        (address targetVault, bool isDep, uint64 usd6) =
            abi.decode(act1.payload, (address, bool, uint64));
        assertEq(targetVault, hlpVault);
        assertTrue(isDep);
        assertGt(usd6, 9_000e6);

        // Advance L1 block & HyperCore vault equity doubles (+100% profit on HyperCore!)
        MockL1BlockPrecompile(HyperCorePrecompiles.L1_BLOCK_NUMBER).setBlockNum(105);
        MockVaultEquityPrecompile(HyperCorePrecompiles.VAULT_EQUITY)
            .setVaultEquity(address(strat), hlpVault, usd6 * 2, 0);

        // Harvest #2: vault shares stay 1:1 with index shares, so the same fee accrual funds
        // ~usd6 again; at 2x HyperCore equity, receipts2 = receipts1 * usd6_2 / (2 * usd6).
        _accrueMainYield();
        vm.prank(keeper);
        (uint256 receipts2,) = v.harvest("");
        (,, uint64 usd6Second) = abi.decode(writer.actionAt(3).payload, (address, bool, uint64));
        assertEq(receipts2, uint256(usd6Second) * receipts1 / (uint256(usd6) * 2));
        assertApproxEqRel(receipts2, receipts1 / 2, 2e16);
    }

    function test_coreWriterStakingDelegateMode() public {
        CoreWriterAccumulationStrategy strat =
            _deployCoreStrat(CoreWriterAccumulationStrategy.CoreMode.STAKING_DELEGATE);
        IndexYieldVault v = _seedVault(address(strat));

        _accrueMainYield();
        vm.prank(keeper);
        v.harvest("");

        MockCoreWriter writer = MockCoreWriter(CoreWriterLib.CORE_WRITER);
        // Dispatches cDeposit (action 4) + tokenDelegate (action 3)
        assertEq(writer.actionCount(), 2);
        assertEq(writer.actionAt(0).actionId, CoreWriterLib.ACTION_STAKING_DEPOSIT);
        assertEq(writer.actionAt(1).actionId, CoreWriterLib.ACTION_TOKEN_DELEGATE);

        (address val, uint64 amtWei, bool isUndel) =
            abi.decode(writer.actionAt(1).payload, (address, uint64, bool));
        assertEq(val, validator);
        assertGt(amtWei, 180e8);
        assertFalse(isUndel);

        // Verify delegatorSummary read precompile valuation
        MockDelegatorSummaryPrecompile(HyperCorePrecompiles.DELEGATOR_SUMMARY)
            .setSummary(address(strat), 200e8, 0, 0, 0);
        // 200 HYPE * $50 = $10,000
        assertEq(strat.liveCoreValueUsd(), 10_000e18);

        // Curator undelegates, then withdraws from staking once that has settled
        vm.startPrank(curator);
        strat.requestCoreWithdraw(100e8);
        assertEq(writer.actionAt(2).actionId, CoreWriterLib.ACTION_TOKEN_DELEGATE);
        strat.finalizeCoreWithdraw(100e8);
        assertEq(writer.actionAt(3).actionId, CoreWriterLib.ACTION_STAKING_WITHDRAW);
        vm.stopPrank();
    }

    function _deployCoreStrat(CoreWriterAccumulationStrategy.CoreMode mode)
        internal
        returns (CoreWriterAccumulationStrategy)
    {
        return new CoreWriterAccumulationStrategy(_coreConfig(mode));
    }

    function _coreConfig(CoreWriterAccumulationStrategy.CoreMode mode)
        internal
        view
        returns (CoreWriterAccumulationStrategy.CoreConfig memory)
    {
        bool isStaking = mode == CoreWriterAccumulationStrategy.CoreMode.STAKING_DELEGATE;
        return CoreWriterAccumulationStrategy.CoreConfig({
            receiptName: "Core Receipt",
            receiptSymbol: "cRCPT",
            indexPool: address(mainPool),
            oracle: oracle,
            maxSlippageBps: 150,
            curator: curator,
            fundingToken: isStaking ? address(whype) : address(usdc),
            settlementToken: isStaking
                ? address(whype)
                : (mode == CoreWriterAccumulationStrategy.CoreMode.SPOT_ORDER
                        ? address(whype)
                        : address(usdc)),
            coreBridgeTarget: bridgeAddr,
            mode: mode,
            coreOrderAsset: 10_107,
            coreQuoteToken: isStaking ? 150 : 0,
            coreTargetToken: 150,
            targetAssetEvm: address(whype),
            coreVault: hlpVault,
            coreValidator: validator,
            maxOrderPremiumBps: 100,
            coreWriter: address(0),
            spotBalanceTarget: address(0),
            vaultEquityTarget: address(0),
            delegatorSummaryTarget: address(0),
            l1BlockTarget: address(0),
            withdrawableTarget: address(0),
            coreSettlementBridge: address(0),
            coreQuoteWeiDecimals: 8,
            coreTargetWeiDecimals: 8,
            targetSzDecimals: 2,
            inFlightL1Blocks: 10,
            fundingIsWrappedNative: false
        });
    }
}
