# SZR Vaults

Principal-preserving yield-accumulation vaults over SZR `IndexPool`s (from `~/SZR`), with a
pluggable strategy interface and Elysium / HyperCore precompile integrations.

Spec: [docs/specs/index-yield-vaults.md](docs/specs/index-yield-vaults.md).

## Architecture

- **`src/vault/IndexYieldVault.sol`** — Pooled ERC-4626-compatible vault holding `IndexPool`
  shares directly. Separates compounding `growthIndex()` yield via a monotonic high-water mark
  (preserving principal invariant), routes harvested shares to an immutable `IYieldStrategy`,
  and streams accumulated output pro-rata over `rewardPeriod`. Withdrawals never touch the
  strategy or oracle and can never be paused.
- **`src/vault/IndexYieldVaultFactory.sol`** — Permissionless factory verifying pools via
  `IIndexPoolFactory.isPool()` and indexing vaults globally and per pool.
- **`src/elysium/HyperCorePrecompiles.sol`** — Raw-ABI `staticcall` readers for HyperCore /
  Elysium L1Read precompiles (`0x0800`..`0x080e`) with strict `returndatasize` guards and
  soft-precompile shim support.
- **`src/elysium/CoreWriterLib.sol`** — Action encoders and dispatchers for HyperCore
  `CoreWriter` (`0x3333...3333`): limit orders, vault transfers, staking deposit/withdraw,
  validator delegation, spot sends, and USD class transfers.
- **`src/elysium/HyperCoreOracle.sol`** — USD oracle reading HyperCore precompiles
  (`spotPx`, `oraclePx`, `markPx`, `bbo`, or fixed USD) with a one-way `switchToNative()`
  upgrade path from Elysium soft-precompile shims.
- **`src/strategies/BaseAccumulationStrategy.sol`** — Shared strategy base exiting `IndexPool`
  shares and enforcing HyperCore oracle slippage bounds on permissionless harvests.
- **`src/strategies/IndexPoolAccumulationStrategy.sol`** — Synchronous EVM accumulation
  strategy (direct pool or two-hop via an external `IndexPool`).
- **`src/strategies/CoreWriterAccumulationStrategy.sol`** — Asynchronous Elysium / HyperCore
  `CoreWriter` strategy supporting `SPOT_ORDER`, `VAULT_DEPOSIT`, and `STAKING_DELEGATE` modes
  with precompile-valued ERC-20 receipt shares for instant streaming to vault depositors.
- **`src/strategies/PerpRatchetStrategy.sol`** + **`src/elysium/CoreWriterPerpLane.sol`** —
  Model C yield-funded principal-safe perpetual ratchet strategy (spec:
  [docs/specs/perp-ratchet-strategy.md](docs/specs/perp-ratchet-strategy.md)). Uses live
  HyperCore perp precompiles (`0x0800`, `0x0803`, `0x0806`, `0x0807`, `0x080f`) across four
  regimes (margin defense, basis-guarded scale-in, emergency deleverage, and automatic profit
  skimming) behind a swappable `IPerpExecutionLane` interface ready for `ElysiumCoreWriter`,
  streaming realized profits back to depositors as USDC or Ratchet-to-Spot tokens.

- **`src/zap/IndexPoolZap.sol`** — Stateless single-token zap (ERC-20 or native `HYPE`/`ETH`)
  working both standalone for SZR `IndexPool`s (`zapJoin`/`zapExit`) and directly with
  `IndexYieldVault` (`zapDepositVault`/`zapRedeemVault`), with full dust refunds and zero
  retained balances (spec: [docs/specs/index-pool-zap.md](docs/specs/index-pool-zap.md)).
- **`src/oracles/ChainlinkOracle.sol`** — Chainlink USD oracle implementing `IHyperCoreOracle`
  so all strategies work natively on Robinhood Chain (Borro stock feeds + USDG) and other EVM
  chains.
- **`src/strategies/MorphoVaultLendingStrategy.sol`** — Yield-on-yield strategy lending
  harvested index yield into Morpho Vault V2 / MetaMorpho and Borro Markets ERC-4626 vaults
  (`bUSDG`, `bSPY`, `bNVDA`, `steakUSDG`, etc.).
- **`src/lending/MorphoVaultRepayer.sol`** & **`src/lending/MorphoCollateralRepayer.sol`** —
  Self-repaying Morpho Blue / Borro loan managers (both vault-yield repayment and zero-wrap
  Morpho `setAuthorization` collateral-growth repayment) with automatic overflow into a
  lending vault once debt hits zero (spec:
  [docs/specs/morpho-borro-lending-repay.md](docs/specs/morpho-borro-lending-repay.md)).
- **`src/strategies/BorroOptionsStrategy.sol`** — Yield-funded weekly stock calls and
  protective puts on Borro `OptionsDesk` (`0x198f...99fe`), enforcing immutable strike, expiry,
  and max-premium guardrails and streaming ITM payouts (`bSPY`/`bNVDA` shares or `USDG`/
  `steakUSDG`) back to `IndexYieldVault` depositors (spec:
  [docs/specs/borro-options-strategy.md](docs/specs/borro-options-strategy.md)).

## Verify

```sh
forge fmt --check
forge build
python3 tools/check_style.py
forge test
```

Run the Elysium and Robinhood Chain (Borro) fork rehearsals:

```sh
ELYSIUM_RPC_URL=https://rpc.elysium.kinetiq.xyz forge test --match-path "test/fork/ElysiumVaultFork.t.sol" -vv
ROBINHOOD_RPC_URL=https://rpc.mainnet.chain.robinhood.com forge test --match-path "test/fork/RobinhoodBorroFork.t.sol" -vv
```
