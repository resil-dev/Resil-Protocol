# Resil Protocol

> **Resil: Defying the Odds**

Resource-native constant-product AMM for [Movement Network M2](https://movementnetwork.xyz/) — engineered for throughput, safety, and parallel execution under Block-STM.

[Movement Move](https://docs.movementnetwork.xyz/devs/move-book/package) · [Network endpoints](https://docs.movementnetwork.xyz/devs/networkEndpoints) · [Explorer (Bardock testnet)](https://explorer.movementnetwork.xyz/?network=bardock+testnet)

---

## Overview

**Resil Protocol** is a high-performance decentralized exchange layer implementing the Uniswap-class invariant \(x \cdot y = k\) with:

| Pillar | What we ship |
|--------|----------------|
| **Safety** | Reserves modeled as `Coin<..>` resources; no duplicate or shadow balances off-ledger. |
| **Fees** | Modular `FeeConfig` (default **30 bps** / 0.3%, cap **100 bps** / 1%) plus **`treasury`**; fee and treasury updates use a **`GovernanceTimelock`** (schedule → delay → permissionless `execute_*`, admin cancel). |
| **Concurrency** | One `Pool<CoinA, CoinB>` resource type per canonical pair; disjoint pairs touch disjoint state keys for Block-STM. |
| **Demo rails** | `FakeBTC` / `FakeUSDT` test assets and a TypeScript path to publish + seed liquidity on Movement testnet. |

---

## Technical excellence

- **Modular architecture** — `fee`, `liquidity_pool`, and `test_utils` are separate concerns: governance-tunable fees, core AMM + LP math, and testnet-only assets without entangling production invariants.
- **Indexer-friendly events** — `aptos_framework::event` / `#[event]`: swaps and LP mint/burn emit `ResilSwapEvent`, `ResilLiquidityMintEvent`, and `ResilLiquidityBurnEvent` with **sender**, **amounts**, **reserves after**, and **timestamp_secs**; fee governance emits `SwapFeeUpdated` / `ProtocolFeeUpdated` with **updated_by** and timestamp.
- **Emergency pause** — `fee::IsPaused` at `@resil`; **`FeeConfig.admin`** toggles **`fee::set_protocol_paused`**. While paused, **swaps** and **add liquidity** abort (`104`); removes and flash paths stay available for unwind.
- **Formal verification path** — Move Prover `spec` scaffolding on swap math and fee helpers (`pragma verify = false` until full pool invariants land); structured for incremental proofs on constant-product steps and fee bounds.
- **Automated deployment** — TypeScript + `@aptos-labs/ts-sdk`: `build-publish-payload`, publish, pool creation, mint, and `add_liquidity_from_balance` for reproducible Movement testnet demos (`scripts/deploy.ts`).
- **Flash swap capability** — Atomic flash liquidity via a **hot potato** `FlashLoanReceipt` (no `drop` / `copy` / `store` / `key`): `flash_swap` withdraws `CoinA`/`CoinB` against `pool_addr` and returns a linear receipt encoding min repayment (`loan + fee` from `fee::swap_fee_bps()`); `repay_flash_swap` **must** consume that receipt in the **same transaction** (composed script / programmable txn), restoring reserves and destroying the potato—so an unsettled flash cannot commit.
- **Price observer (TWAP oracle)** — `get_cumulative_price_a_in_b` exposes a **`u128`** cumulative of spot `reserve_b/reserve_a` over on-chain seconds (Uniswap V2–style). External protocols read \((C_2-C_1)/(t_2-t_1)\) between calls for a manipulation-resistant **decentralized oracle**; normalize by coin decimals off-chain. Details and caveats are in the `liquidity_pool` module docstring.

---

## Why Move?

Move’s **resource-oriented** model maps financial state to *linear* resources: coins exist as values that must be explicitly merged, split, or destroyed. For a DEX, that means:

- Reserves cannot “vanish” through a stray balance update — the type system and borrow rules enforce conservation at compile time.
- **Capabilities** (`MintCapability`, `BurnCapability`) gate LP supply changes; swap paths use `merge` / `extract` only.
- **Generics** encode pairs as `Pool<CoinA, CoinB>` so each market is a distinct on-chain type instance rather than a row in a shared hot map — a prerequisite for predictable scaling on high-throughput networks.

Move lets Resil express **intent-level safety** (what must not happen) as *structural* invariants, not post-hoc checks bolted onto a mutable global ledger.

---

## Parallel execution architecture

Movement inherits **Aptos-style parallel execution** (Block-STM): the executor speculatively runs transactions and commits non-conflicting batches at high throughput.

Resil is shaped for that model:

1. **Per-pair resources** — Each canonical pair `(CoinA, CoinB)` with `CoinA` structurally before `CoinB` stores its reserves in a dedicated `Pool<CoinA, CoinB>` at the protocol address. Trades on `ETH/USDT` and `ETH/DAI` do not contend on the same resource key.

2. **Canonical ordering** — `type_info::type_of` for each coin type, compared with `comparator::compare`, enforces a single pool identity per unordered pair, preventing duplicate liquidity fragmentation.

3. **Read-mostly global fee cell** — `FeeConfig` lives once at `@resil`; swaps read a hot, rarely updated config version. The dominant write set remains per-pool reserves.

```mermaid
flowchart LR
  subgraph writers [Typical swap hot path]
    W1["borrow_mut Pool&lt;A,B&gt;"]
    W2["borrow_mut Pool&lt;C,D&gt;"]
  end
  subgraph stm [Block-STM]
    STM["Conflict-aware commit"]
  end
  W1 --> STM
  W2 --> STM
```

**Intuition:** markets scale *horizontally* with the number of pairs, not *serially* through one global `Universe` mutex — the right substrate for an odds-making, order-flow-heavy DEX narrative.

---

## Repository layout

| Path | Description |
|------|-------------|
| `sources/liquidity_pool.move` | Core AMM: pool, LP token, swaps, liquidity, flash loan, cumulative-price oracle, prover scaffolding. |
| `sources/fee.move` | `FeeConfig` (admin, treasury, fees), `GovernanceTimelock`, schedule/execute/cancel for fees & treasury, pause, `amount_after_swap_fee`. |
| `sources/test_utils.move` | `FakeBTC` / `FakeUSDT` + gated minters for testnet demos. |
| `scripts/deploy.ts` | Publish + pool bootstrap using `@aptos-labs/ts-sdk` against Movement RPC. |
| `Move.toml` | Package manifest; pins Movement `aptos-framework` git dependency. |

---

## Movement M2 testnet demo

**Requirements:** Node **≥ 20**, [Movement CLI](https://docs.movementnetwork.xyz/devs/tutorials/build) or `aptos` CLI, and a funded key on Bardock testnet.

1. **Install JS tooling**

   ```bash
   npm install
   cp .env.example .env
   # set PRIVATE_KEY=... (hex)
   ```

2. **Configure network** (defaults target public endpoints; override if needed — see [Network endpoints](https://docs.movementnetwork.xyz/devs/networkEndpoints)):

   - `MOVEMENT_RPC_URL` — REST API (e.g. `https://testnet.movementnetwork.xyz/v1`)
   - `MOVEMENT_FAUCET_URL` — faucet base URL for gas (optional if you fund manually)

3. **Run deployment**

   ```bash
   npm run deploy
   ```

   The script:

   - Builds `publish_payload.json` via `move build-publish-payload` (detects `movement` or `aptos` on `PATH`, or set `MOVE_CLI`).
   - Publishes **ResilProtocol** with `resil = <your publisher address>`.
   - **`FeeConfig`**, **`IsPaused`**, and **`GovernanceTimelock`** are created automatically in `liquidity_pool::init_module` / `fee::initialize` (no extra transaction).
   - Registers the **FakeBTC / FakeUSDT** pool, mints demo balances, and calls `add_liquidity_from_balance`.

   **First-run only:** `create_pool` aborts if the pool already exists. For iterative work, set `SKIP_PUBLISH=1` after a successful publish and adjust the script / submit follow-up txs manually.

4. **Default seed amounts**

   Environment variables `INITIAL_FAKE_BTC_RAW` and `INITIAL_FAKE_USDT_RAW` control raw units (**8** decimals on fBTC, **6** on fUSDT). Sensible defaults match a deep demo book (see `scripts/deploy.ts`).

---

## Security note — `test_utils`

`test_utils` mints are **restricted to `@resil`** (the package publisher). They exist solely to unblock demos on public testnets. **Do not treat FakeBTC / FakeUSDT as production assets** — replace with canonical bridged or native Movement assets before any mainnet deployment.

---

## Build (Move only)

```bash
movement move compile --named-addresses resil=0xYOUR_ADDRESS
# or
aptos move compile --named-addresses resil=0xYOUR_ADDRESS
```

---

## License

This repository is provided for research, grants, and ecosystem development. Specify your license (e.g. Apache-2.0 or MIT) before public release; the default assumption is **all rights reserved** until a `LICENSE` file is added.

---

*Resil: Defying the Odds — precision liquidity, engineered for Movement.*
