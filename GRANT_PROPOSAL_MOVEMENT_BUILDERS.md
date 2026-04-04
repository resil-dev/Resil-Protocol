# Resil Protocol — Movement Builders Grant Application

**Applicant:** [Name / team] · **Project:** Resil Protocol · **Track:** Movement M2 — High-Performance DEX

---

## Vision: Why Resil?

**Resil** is a constant-product AMM built natively on Movement — designed around a simple idea: **resilience is not optional.** Markets should keep working when infrastructure is stressed, when liquidity fragments, and when builders cannot count on a quiet environment. The name is deliberate: financial infrastructure that survives pressure must be **safe by construction**, not safe by hope.

We chose **Move** because resource-oriented programming maps directly to how a DEX ought to behave: reserves are linear `Coin` resources; mint and burn are capability-gated; swaps compose through explicit merge/extract paths — reducing whole classes of phantom-mint and balance-drift bugs before deployment. On Movement, **parallel execution (Block-STM)** is not a slide-deck feature but a **design constraint we embraced**: each canonical pair is an isolated `Pool<CoinA, CoinB>` resource type, so disjoint pools scale without serializing the entire protocol through one hot global map. Resil is built for throughput and for the kind of **honest, composable DeFi** that a high-performance L2 was meant to enable.

---

## Technical Excellence

Resil is **modular by design**, not a monolithic script — **safety by construction** at every layer:

- **`fee.move`** — Governance-ready fee parameters (default 30 bps, hard-capped tuning), **timelock-shaped scheduling** for fee and treasury updates (permissionless post-ETA execution), events, and **no redeploy** to retune economics.  
- **`liquidity_pool.move`** — Core \(x \cdot y = k\) engine, Uniswap-style minimum liquidity, strict coin conservation, and **initial Move Prover scaffolding** (`spec` blocks on swap math and fee helpers) to expand into full invariant proofs.  
- **`test_utils.move`** — Testnet fake assets for reproducible demos, gated to the publisher account.  
- **Advanced DeFi primitives** — **Atomic flash liquidity** using Move’s type system as the enforcement mechanism: a **`FlashLoanReceipt` hot potato** (no `drop` / `copy` / `store` / `key`) **cannot** be held across transactions, so borrowed reserves **must** be repaid in the **same atomic transaction** via `repay_flash_loan` / `repay_flash_swap`, with premium routed to LPs — **composability without silent reentrancy or unsettled loans**. In parallel, a **built-in TWAP-style price observer** maintains a **`u128` cumulative accumulator** over on-chain time (`oracle_cumulative_a_in_b`), giving integrators **manipulation-resistant reference pricing** (windowed TWAPs from cumulative deltas) instead of trusting a single spot ratio — **oracle semantics enforced by construction**, not by off-chain policy alone.  
- **Emergency pause** — **`IsPaused`**, controlled by governance, is a **critical safety feature for protocol resilience**: while active, it **blocks new swaps and add-liquidity** (attack / incident surface reduction) but **does not** trap liquidity — **removals and flash repayment paths remain available** so users and integrators can unwind. This is **defense in depth** aligned with **safety by construction**: halt the risky ingress, preserve the honest egress.

We ship **automated, SDK-driven deployment** (`@aptos-labs/ts-sdk`): publish payload generation, package publication, pool creation, minting, initial liquidity, and **swap payload helpers** — aligned with Movement’s Bardock testnet workflow so reviewers and partners can **verify the stack in one command**. This is grant-grade engineering: auditable on-chain behavior *and* a path from repo to live pool that does not depend on hand-rolled transactions.

---

## Why Now

I am sixteen, building from Ukraine — roughly **four kilometers from active front-line conditions**. That is not an appeal for sympathy; it is **context for urgency**. When borders, banks, and normalcy are under stress, **credibly neutral settlement** matters more, not less. Building Resil under pressure is proof of a thesis Movement itself champions: **decentralized finance is not a luxury product of stable geographies** — it is infrastructure that can continue when centralized alternatives fail. Supporting this work means funding a builder who is already living the “unstoppable stack” narrative — and who is committing to ship **correctness, documentation, and deployment tooling** that others can reuse on Movement M2.

---

## Milestones

| Phase | Scope | Status |
|--------|--------|--------|
| **Milestone 1** | Core AMM (`fee`, `liquidity_pool`, `test_utils`); **atomic flash loans** (hot-potato `FlashLoanReceipt`); **on-chain TWAP oracle** (cumulative price observer); **emergency pause**; governance / timelock scaffolding in `fee`; **testnet deployment path**; **TypeScript/SDK integration** (quotes, reserves, swap payloads); README and reproducible bootstrap | **Delivered — testnet-ready codebase** (flash, oracle, pause, and related entrypoints **already implemented and shipping in-tree**) |
| **Milestone 2** | **Professional security audit**, remediation, hardened deployment playbooks, **Movement mainnet launch** with production asset policy (non-test mints) | Planned |
| **Milestone 3** | **Liquidity mining programs**, **on-chain governance** flows (fee schedules, parameter upgrades, treasury / LM budget if applicable) | Planned |

---

## Budget Request

**$50,000 (USD)** for **Milestones 1 and 2** combined — **unchanged in size, higher in delivered baseline value**: **Milestone 1** is not only a constant-product pool and scripts; it now includes **production-grade adjacent infrastructure** already merged: **atomic flash liquidity (hot potato)**, a **manipulation-resistant TWAP oracle surface**, **emergency pause** for operational resilience, **timelock-ready governance hooks** for fees and treasury, and **SDK-level integration** for quotes, reserves, and swaps. Formalizing **Milestone 1** means recognizing that **auditors and partners inherit this advanced stack as the starting line**, not a future stretch goal. **Milestone 2** remains **full execution** — external security review, remediation, mainnet deployment, and operational readiness. The ask reflects the gap between a **feature-rich, testnet-proven** codebase and **production infrastructure others can rely on**: reviewed bytecode, upgrade and incident clarity, and deployment discipline that matches what is on-chain.

We are asking Movement Foundation to back **technically serious, emotionally urgent** work — **Resil: defying the odds** not as marketing, but as engineering discipline under real-world constraint.

---

*Submitted for consideration under the **Movement Builders** program.*
