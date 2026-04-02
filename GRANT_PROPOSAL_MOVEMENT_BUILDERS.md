# Resil Protocol — Movement Builders Grant Application

**Applicant:** [Name / team] · **Project:** Resil Protocol · **Track:** Movement M2 — High-Performance DEX

---

## Vision: Why Resil?

**Resil** is a constant-product AMM built natively on Movement — designed around a simple idea: **resilience is not optional.** Markets should keep working when infrastructure is stressed, when liquidity fragments, and when builders cannot count on a quiet environment. The name is deliberate: financial infrastructure that survives pressure must be **safe by construction**, not safe by hope.

We chose **Move** because resource-oriented programming maps directly to how a DEX ought to behave: reserves are linear `Coin` resources; mint and burn are capability-gated; swaps compose through explicit merge/extract paths — reducing whole classes of phantom-mint and balance-drift bugs before deployment. On Movement, **parallel execution (Block-STM)** is not a slide-deck feature but a **design constraint we embraced**: each canonical pair is an isolated `Pool<CoinA, CoinB>` resource type, so disjoint pools scale without serializing the entire protocol through one hot global map. Resil is built for throughput and for the kind of **honest, composable DeFi** that a high-performance L2 was meant to enable.

---

## Technical Excellence

Resil is **modular by design**, not a monolithic script:

- **`fee.move`** — Governance-ready fee parameters (default 30 bps), events, and bounded tuning without redeploying pool logic.  
- **`liquidity_pool.move`** — Core \(x \cdot y = k\) engine, Uniswap-style minimum liquidity, strict coin conservation, and **initial Move Prover scaffolding** (`spec` blocks on swap math and fee helpers) to expand into full invariant proofs.  
- **`test_utils.move`** — Testnet fake assets for reproducible demos, gated to the publisher account.

We ship **automated, SDK-driven deployment** (`@aptos-labs/ts-sdk`): publish payload generation, package publication, pool creation, minting, and initial liquidity — aligned with Movement’s Bardock testnet workflow so reviewers and partners can **verify the stack in one command**. This is grant-grade engineering: auditable on-chain behavior *and* a path from repo to live pool that does not depend on hand-rolled transactions.

---

## Why Now

I am sixteen, building from Ukraine — roughly **four kilometers from active front-line conditions**. That is not an appeal for sympathy; it is **context for urgency**. When borders, banks, and normalcy are under stress, **credibly neutral settlement** matters more, not less. Building Resil under pressure is proof of a thesis Movement itself champions: **decentralized finance is not a luxury product of stable geographies** — it is infrastructure that can continue when centralized alternatives fail. Supporting this work means funding a builder who is already living the “unstoppable stack” narrative — and who is committing to ship **correctness, documentation, and deployment tooling** that others can reuse on Movement M2.

---

## Milestones

| Phase | Scope | Status |
|--------|--------|--------|
| **Milestone 1** | Core AMM (`fee`, `liquidity_pool`, `test_utils`), **testnet deployment path**, **TypeScript/SDK integration**, README and reproducible bootstrap | **Done** |
| **Milestone 2** | **Professional security audit**, remediation, hardened deployment playbooks, **Movement mainnet launch** with production asset policy (non-test mints) | Planned |
| **Milestone 3** | **Liquidity mining programs**, **on-chain governance** flows (fee schedules, parameter upgrades, treasury / LM budget if applicable) | Planned |

---

## Budget Request

**$50,000 (USD)** for **Milestones 1 and 2** combined: recognition and formalization of **Milestone 1** (already delivered — core AMM, testnet reproducibility, SDK integration, documentation) as the audited baseline, and **full execution of Milestone 2** — external security review, mitigation, mainnet deployment, and operational readiness. The ask reflects the gap between a credible testnet demo and **production infrastructure others can rely on**: reviewed bytecode, upgrade and incident clarity, and deployment discipline that matches what is on-chain.

We are asking Movement Foundation to back **technically serious, emotionally urgent** work — **Resil: defying the odds** not as marketing, but as engineering discipline under real-world constraint.

---

*Submitted for consideration under the **Movement Builders** program.*
