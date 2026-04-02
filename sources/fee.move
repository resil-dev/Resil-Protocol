/// Modular fee configuration for Resil Protocol AMM pools.
///
/// **Governance path:** `FeeConfig` keeps an explicit `admin` and bounded `swap_fee_bps`.
/// Future protocol fees (treasury clip) are reserved in `protocol_fee_bps` without routing
/// funds yet—pools read `swap_fee_bps` on each swap so governance can retune economics
/// without redeploying pool bytecode.
///
/// **Parallel execution:** Fee state is a single versioned resource at `@resil`. Block-STM
/// handles reads across transactions; fee *updates* are rare compared to hot swap writes on
/// per-pair `Pool<CoinA, CoinB>` resources (see `liquidity_pool`).
module resil::fee {
    friend resil::liquidity_pool;

    use std::signer;
    use aptos_framework::event;

    /// Basis points denominator (100% = 10_000 bps).
    const BPS_DENOMINATOR: u64 = 10_000;
    /// Default swap fee: 0.3% = 30 bps (Uniswap-style default).
    const DEFAULT_SWAP_FEE_BPS: u64 = 30;
    /// Hard ceiling for governance tuning (10%); production governance may lower further via off-chain policy.
    const MAX_SWAP_FEE_BPS: u64 = 1_000;

    const E_NOT_PUBLISHER: u64 = 1;
    const E_ALREADY_INITIALIZED: u64 = 2;
    const E_FEE_TOO_HIGH: u64 = 3;
    const E_UNAUTHORIZED: u64 = 4;

    /// On-chain fee parameters. Published once under `@resil` next to pool resources.
    struct FeeConfig has key {
        /// Swap fee taken from input, in basis points (e.g. 30 -> 0.3%).
        swap_fee_bps: u64,
        /// Reserved for future treasury / protocol fee on swaps (0 = disabled).
        protocol_fee_bps: u64,
        /// Address allowed to call `set_swap_fee_bps` / `set_protocol_fee_bps`.
        /// Replace with multisig / object-based governance in production.
        admin: address,
    }

    #[event]
    struct SwapFeeUpdated has drop, store {
        old_bps: u64,
        new_bps: u64,
    }

    #[event]
    struct ProtocolFeeUpdated has drop, store {
        old_bps: u64,
        new_bps: u64,
    }

    /// Initialize fee configuration during package publication (`init_module` / publish hook).
    public(friend) fun initialize(publisher: &signer, admin: address, initial_swap_fee_bps: u64) {
        let addr = signer::address_of(publisher);
        assert!(addr == @resil, E_NOT_PUBLISHER);
        assert!(!exists<FeeConfig>(addr), E_ALREADY_INITIALIZED);
        assert!(initial_swap_fee_bps <= MAX_SWAP_FEE_BPS, E_FEE_TOO_HIGH);

        move_to(
            publisher,
            FeeConfig {
                swap_fee_bps: initial_swap_fee_bps,
                protocol_fee_bps: 0,
                admin,
            },
        );
    }

    /// Default fee clients and scripts should display when reading docs/off-chain (mirrors on-chain default constant).
    public fun default_swap_fee_bps(): u64 {
        DEFAULT_SWAP_FEE_BPS
    }

    public fun bps_denominator(): u64 {
        BPS_DENOMINATOR
    }

    public fun max_swap_fee_bps(): u64 {
        MAX_SWAP_FEE_BPS
    }

    /// Read active swap fee (hot path for pools). Single `borrow_global` at `@resil`.
    public fun swap_fee_bps(): u64 acquires FeeConfig {
        borrow_global<FeeConfig>(@resil).swap_fee_bps
    }

    public fun protocol_fee_bps(): u64 acquires FeeConfig {
        borrow_global<FeeConfig>(@resil).protocol_fee_bps
    }

    public fun admin(): address acquires FeeConfig {
        borrow_global<FeeConfig>(@resil).admin
    }

    /// Governance: update swap fee (clamped by max). Emits event for indexers / audits.
    public entry fun set_swap_fee_bps(governance: &signer, new_bps: u64) acquires FeeConfig {
        let cfg = borrow_global_mut<FeeConfig>(@resil);
        assert!(signer::address_of(governance) == cfg.admin, E_UNAUTHORIZED);
        assert!(new_bps <= MAX_SWAP_FEE_BPS, E_FEE_TOO_HIGH);
        let old = cfg.swap_fee_bps;
        cfg.swap_fee_bps = new_bps;
        event::emit(SwapFeeUpdated { old_bps: old, new_bps: new_bps });
    }

    /// Governance: reserved protocol fee knob (no fund routing in this module).
    public entry fun set_protocol_fee_bps(governance: &signer, new_bps: u64) acquires FeeConfig {
        let cfg = borrow_global_mut<FeeConfig>(@resil);
        assert!(signer::address_of(governance) == cfg.admin, E_UNAUTHORIZED);
        assert!(new_bps <= MAX_SWAP_FEE_BPS, E_FEE_TOO_HIGH);
        let old = cfg.protocol_fee_bps;
        cfg.protocol_fee_bps = new_bps;
        event::emit(ProtocolFeeUpdated { old_bps: old, new_bps: new_bps });
    }

    /// Apply fee on *input* amount: `floor(amount_in * (BPS - fee_bps) / BPS)` (Uniswap-style rounding).
    /// This matches LP-accruing fee semantics and avoids the “zero fee on small trades” pitfall of
    /// `amount - floor(amount * fee / BPS)` when `amount * fee < BPS`.
    public fun amount_after_swap_fee(amount_in: u64, fee_bps: u64): u64 {
        assert!(fee_bps <= MAX_SWAP_FEE_BPS, E_FEE_TOO_HIGH);
        if (amount_in == 0) {
            return 0
        };
        let bps = (BPS_DENOMINATOR as u128);
        let f = (fee_bps as u128);
        (((amount_in as u128) * (bps - f)) / bps) as u64
    }

    spec module {
        pragma verify = false;
    }

    spec amount_after_swap_fee {
        pragma aborts_if_is_partial;
        aborts_if fee_bps > MAX_SWAP_FEE_BPS;
        ensures result.to_int() <= amount_in.to_int();
    }

    #[test_only]
    /// Bypass `friend` visibility for unit tests in this package.
    public fun init_for_test(publisher: &signer, admin: address) {
        let addr = signer::address_of(publisher);
        if (exists<FeeConfig>(addr)) {
            return
        };
        assert!(addr == @resil, E_NOT_PUBLISHER);
        move_to(
            publisher,
            FeeConfig {
                swap_fee_bps: DEFAULT_SWAP_FEE_BPS,
                protocol_fee_bps: 0,
                admin,
            },
        );
    }
}
