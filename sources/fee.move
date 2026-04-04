/// Modular fee configuration and **timelock-shaped governance** for Resil Protocol.
///
/// **Fee caps (0–1%):** `swap_fee_bps` and `protocol_fee_bps` are bounded by **`max_swap_fee_bps()`** (100 bps).
/// Default swap fee remains **30 bps** (0.3%).
///
/// **Treasury:** `FeeConfig.treasury` receives **`protocol_fee_bps`** of each swap’s fee delta (input coin),
/// skimmed in `liquidity_pool` during swaps. The treasury account must **register** that coin type or `coin::deposit` aborts.
///
/// **Timelock (DAO-ready):** Fee and treasury changes use **`GovernanceTimelock`**: the admin
/// **`schedule_*`** updates; after **`timelock_delay_secs`** anyone may **`execute_*`** (permissionless
/// execution, censorship-resistant). The admin may **`cancel_*`** before execution. Replace
/// **`FeeConfig.admin`** with a timelock / multisig object address when decentralizing — no storage
/// migration required beyond pointing `admin` at the new controller.
///
/// **Instant (emergency):** `set_protocol_paused` remains immediate for **`FeeConfig.admin`** only.
///
/// **Parallel execution:** Fee + timelock are single resources at `@resil`; hot swap paths only read
/// `swap_fee_bps` (see `liquidity_pool`).
///
/// **Events:** Schedule / execute / cancel / delay changes use `aptos_framework::event` for indexers.
///
/// **Pause:** `IsPaused` at `@resil`; **`FeeConfig.admin`** calls `set_protocol_paused`.
module resil::fee {
    friend resil::liquidity_pool;

    use std::option::{Self, Option};
    use std::signer;

    use aptos_framework::event;
    use aptos_framework::timestamp;

    use resil::errors;

    /// Basis points denominator (100% = 10_000 bps).
    const BPS_DENOMINATOR: u64 = 10_000;
    /// Default swap fee: 0.3% = 30 bps (Uniswap-style default).
    const DEFAULT_SWAP_FEE_BPS: u64 = 30;
    /// Hard ceiling for **swap** and **protocol** fee knobs: **1%** = 100 bps (governance cannot exceed).
    const MAX_SWAP_FEE_BPS: u64 = 100;

    /// Default delay between `schedule_*` and executable `execute_*` (1 day).
    const DEFAULT_TIMELOCK_DELAY_SECS: u64 = 86_400;
    /// Minimum configurable timelock delay (0 = same-block execution after schedule, for testnets).
    const MIN_TIMELOCK_DELAY_SECS: u64 = 0;
    /// Maximum configurable timelock delay (7 days).
    const MAX_TIMELOCK_DELAY_SECS: u64 = 604_800;

    const MAX_U64: u128 = 18446744073709551615;

    /// On-chain fee parameters + treasury. Published once under `@resil`.
    /// `public` so sibling modules / Move Prover specs can use `exists<fee::FeeConfig>(@resil)`.
    struct FeeConfig has key {
        /// Swap fee on input, in basis points (e.g. 30 -> 0.3%).
        swap_fee_bps: u64,
        /// Reserved for treasury clip on swaps (0 = disabled in current pool logic).
        protocol_fee_bps: u64,
        /// Controller for schedules, pause, timelock delay, and cancellations.
        admin: address,
        /// Protocol treasury (revenue routing, governance multisig, etc.).
        treasury: address,
    }

    /// Pending governance actions. **`execute_*`** is permissionless once `execute_after_secs` has passed.
    struct GovernanceTimelock has key {
        /// Added to `timestamp::now_seconds()` at `schedule_*` to set `execute_after_secs`.
        timelock_delay_secs: u64,
        pending_swap_fee: Option<PendingSwapFeeUpdate>,
        pending_protocol_fee: Option<PendingProtocolFeeUpdate>,
        pending_treasury: Option<PendingTreasuryUpdate>,
    }

    struct PendingSwapFeeUpdate has copy, drop, store {
        new_swap_fee_bps: u64,
        execute_after_secs: u64,
    }

    struct PendingProtocolFeeUpdate has copy, drop, store {
        new_protocol_fee_bps: u64,
        execute_after_secs: u64,
    }

    struct PendingTreasuryUpdate has copy, drop, store {
        new_treasury: address,
        execute_after_secs: u64,
    }

    /// Global protocol pause (swaps + add liquidity). **`FeeConfig.admin`** toggles via `set_protocol_paused`.
    struct IsPaused has key {
        paused: bool,
    }

    #[event]
    struct SwapFeeUpdated has drop, store {
        updated_by: address,
        old_bps: u64,
        new_bps: u64,
        timestamp_secs: u64,
    }

    #[event]
    struct ProtocolFeeUpdated has drop, store {
        updated_by: address,
        old_bps: u64,
        new_bps: u64,
        timestamp_secs: u64,
    }

    #[event]
    struct TreasuryUpdated has drop, store {
        updated_by: address,
        old_treasury: address,
        new_treasury: address,
        timestamp_secs: u64,
    }

    #[event]
    struct SwapFeeScheduleCreated has drop, store {
        scheduled_by: address,
        new_bps: u64,
        execute_after_secs: u64,
        timestamp_secs: u64,
    }

    #[event]
    struct ProtocolFeeScheduleCreated has drop, store {
        scheduled_by: address,
        new_bps: u64,
        execute_after_secs: u64,
        timestamp_secs: u64,
    }

    #[event]
    struct TreasuryScheduleCreated has drop, store {
        scheduled_by: address,
        new_treasury: address,
        execute_after_secs: u64,
        timestamp_secs: u64,
    }

    #[event]
    struct SwapFeeScheduleCancelled has drop, store {
        cancelled_by: address,
        timestamp_secs: u64,
    }

    #[event]
    struct ProtocolFeeScheduleCancelled has drop, store {
        cancelled_by: address,
        timestamp_secs: u64,
    }

    #[event]
    struct TreasuryScheduleCancelled has drop, store {
        cancelled_by: address,
        timestamp_secs: u64,
    }

    #[event]
    struct TimelockDelayUpdated has drop, store {
        updated_by: address,
        old_delay_secs: u64,
        new_delay_secs: u64,
        timestamp_secs: u64,
    }

    /// Initialize fee + governance timelock during package publication (`init_module` / publish hook).
    public(friend) fun initialize(publisher: &signer, admin: address, initial_swap_fee_bps: u64) {
        let addr = signer::address_of(publisher);
        assert!(addr == @resil, errors::not_authorized_publisher());
        assert!(!exists<FeeConfig>(addr), errors::fee_config_already_initialized());
        assert!(!exists<IsPaused>(addr), errors::fee_config_already_initialized());
        assert!(!exists<GovernanceTimelock>(addr), errors::fee_config_already_initialized());
        assert!(initial_swap_fee_bps <= MAX_SWAP_FEE_BPS, errors::fee_bps_above_max());

        move_to(
            publisher,
            FeeConfig {
                swap_fee_bps: initial_swap_fee_bps,
                protocol_fee_bps: 0,
                admin,
                treasury: admin,
            },
        );
        move_to(publisher, IsPaused { paused: false });
        move_to(
            publisher,
            GovernanceTimelock {
                timelock_delay_secs: DEFAULT_TIMELOCK_DELAY_SECS,
                pending_swap_fee: option::none(),
                pending_protocol_fee: option::none(),
                pending_treasury: option::none(),
            },
        );
    }

    public fun default_swap_fee_bps(): u64 {
        DEFAULT_SWAP_FEE_BPS
    }

    public fun bps_denominator(): u64 {
        BPS_DENOMINATOR
    }

    /// Maximum **swap** or **protocol** fee the timelock path may apply (100 bps = 1%).
    public fun max_swap_fee_bps(): u64 {
        MAX_SWAP_FEE_BPS
    }

    public fun default_timelock_delay_secs(): u64 {
        DEFAULT_TIMELOCK_DELAY_SECS
    }

    public fun min_timelock_delay_secs(): u64 {
        MIN_TIMELOCK_DELAY_SECS
    }

    public fun max_timelock_delay_secs(): u64 {
        MAX_TIMELOCK_DELAY_SECS
    }

    public fun swap_fee_bps(): u64 acquires FeeConfig {
        borrow_global<FeeConfig>(@resil).swap_fee_bps
    }

    public fun protocol_fee_bps(): u64 acquires FeeConfig {
        borrow_global<FeeConfig>(@resil).protocol_fee_bps
    }

    public fun admin(): address acquires FeeConfig {
        borrow_global<FeeConfig>(@resil).admin
    }

    public fun treasury(): address acquires FeeConfig {
        borrow_global<FeeConfig>(@resil).treasury
    }

    public fun timelock_delay_secs(): u64 acquires GovernanceTimelock {
        borrow_global<GovernanceTimelock>(@resil).timelock_delay_secs
    }

    /// `(has_pending, new_bps_or_zero, execute_after_secs_or_zero)`
    public fun pending_swap_fee_status(): (bool, u64, u64) acquires GovernanceTimelock {
        let gl = borrow_global<GovernanceTimelock>(@resil);
        if (option::is_some(&gl.pending_swap_fee)) {
            let p = option::borrow(&gl.pending_swap_fee);
            (true, p.new_swap_fee_bps, p.execute_after_secs)
        } else {
            (false, 0, 0)
        }
    }

    /// `(has_pending, new_bps_or_zero, execute_after_secs_or_zero)`
    public fun pending_protocol_fee_status(): (bool, u64, u64) acquires GovernanceTimelock {
        let gl = borrow_global<GovernanceTimelock>(@resil);
        if (option::is_some(&gl.pending_protocol_fee)) {
            let p = option::borrow(&gl.pending_protocol_fee);
            (true, p.new_protocol_fee_bps, p.execute_after_secs)
        } else {
            (false, 0, 0)
        }
    }

    /// `(has_pending, new_treasury_or_@0x0, execute_after_secs_or_zero)`
    public fun pending_treasury_status(): (bool, address, u64) acquires GovernanceTimelock {
        let gl = borrow_global<GovernanceTimelock>(@resil);
        if (option::is_some(&gl.pending_treasury)) {
            let p = option::borrow(&gl.pending_treasury);
            (true, p.new_treasury, p.execute_after_secs)
        } else {
            (false, @0x0, 0)
        }
    }

    public fun protocol_paused(): bool acquires IsPaused {
        borrow_global<IsPaused>(@resil).paused
    }

    /// **`FeeConfig.admin` only:** pause or unpause trading and new liquidity deposits (immediate).
    public entry fun set_protocol_paused(governance: &signer, paused: bool) acquires FeeConfig, IsPaused {
        let who = signer::address_of(governance);
        let cfg = borrow_global<FeeConfig>(@resil);
        assert!(who == cfg.admin, errors::fee_not_governance_admin());
        borrow_global_mut<IsPaused>(@resil).paused = paused;
    }

    /// **`FeeConfig.admin` only:** set delay used by future `schedule_*` calls (existing pendings unchanged).
    public entry fun set_timelock_delay_secs(governance: &signer, new_delay_secs: u64) acquires FeeConfig, GovernanceTimelock {
        let who = signer::address_of(governance);
        let cfg = borrow_global<FeeConfig>(@resil);
        assert!(who == cfg.admin, errors::fee_not_governance_admin());
        assert!(
            new_delay_secs >= MIN_TIMELOCK_DELAY_SECS && new_delay_secs <= MAX_TIMELOCK_DELAY_SECS,
            errors::governance_timelock_delay_out_of_range(),
        );
        let gl = borrow_global_mut<GovernanceTimelock>(@resil);
        let old = gl.timelock_delay_secs;
        gl.timelock_delay_secs = new_delay_secs;
        event::emit(TimelockDelayUpdated {
            updated_by: who,
            old_delay_secs: old,
            new_delay_secs,
            timestamp_secs: timestamp::now_seconds(),
        });
    }

    /// Schedule swap fee change; executable after timelock. Replaces any prior pending swap fee schedule.
    public entry fun schedule_swap_fee_update(governance: &signer, new_swap_fee_bps: u64) acquires FeeConfig, GovernanceTimelock {
        let who = signer::address_of(governance);
        let cfg = borrow_global<FeeConfig>(@resil);
        assert!(who == cfg.admin, errors::fee_not_governance_admin());
        assert!(new_swap_fee_bps <= MAX_SWAP_FEE_BPS, errors::fee_bps_above_max());
        let now = timestamp::now_seconds();
        let delay = borrow_global<GovernanceTimelock>(@resil).timelock_delay_secs;
        let execute_after_secs = execute_after_from_now(now, delay);
        let gl = borrow_global_mut<GovernanceTimelock>(@resil);
        gl.pending_swap_fee = option::some(PendingSwapFeeUpdate { new_swap_fee_bps, execute_after_secs });
        event::emit(SwapFeeScheduleCreated {
            scheduled_by: who,
            new_bps: new_swap_fee_bps,
            execute_after_secs,
            timestamp_secs: now,
        });
    }

    /// Permissionless after ETA. Applies pending swap fee to `FeeConfig`.
    public entry fun execute_swap_fee_update(executor: &signer) acquires FeeConfig, GovernanceTimelock {
        let now = timestamp::now_seconds();
        let who = signer::address_of(executor);
        let gl = borrow_global_mut<GovernanceTimelock>(@resil);
        assert!(option::is_some(&gl.pending_swap_fee), errors::governance_no_pending_update());
        let pending = *option::borrow(&gl.pending_swap_fee);
        assert!(now >= pending.execute_after_secs, errors::governance_timelock_not_ready());
        gl.pending_swap_fee = option::none();
        let cfg = borrow_global_mut<FeeConfig>(@resil);
        let old = cfg.swap_fee_bps;
        cfg.swap_fee_bps = pending.new_swap_fee_bps;
        event::emit(SwapFeeUpdated {
            updated_by: who,
            old_bps: old,
            new_bps: pending.new_swap_fee_bps,
            timestamp_secs: now,
        });
    }

    /// **`FeeConfig.admin` only:** abort pending swap fee schedule before execution.
    public entry fun cancel_swap_fee_schedule(governance: &signer) acquires FeeConfig, GovernanceTimelock {
        let who = signer::address_of(governance);
        let cfg = borrow_global<FeeConfig>(@resil);
        assert!(who == cfg.admin, errors::fee_not_governance_admin());
        let gl = borrow_global_mut<GovernanceTimelock>(@resil);
        assert!(option::is_some(&gl.pending_swap_fee), errors::governance_no_pending_update());
        gl.pending_swap_fee = option::none();
        event::emit(SwapFeeScheduleCancelled {
            cancelled_by: who,
            timestamp_secs: timestamp::now_seconds(),
        });
    }

    /// Schedule protocol fee bps (treasury clip knob); same timelock pattern as swap fee.
    public entry fun schedule_protocol_fee_update(governance: &signer, new_protocol_fee_bps: u64) acquires FeeConfig, GovernanceTimelock {
        let who = signer::address_of(governance);
        let cfg = borrow_global<FeeConfig>(@resil);
        assert!(who == cfg.admin, errors::fee_not_governance_admin());
        assert!(new_protocol_fee_bps <= MAX_SWAP_FEE_BPS, errors::fee_bps_above_max());
        let now = timestamp::now_seconds();
        let delay = borrow_global<GovernanceTimelock>(@resil).timelock_delay_secs;
        let execute_after_secs = execute_after_from_now(now, delay);
        let gl = borrow_global_mut<GovernanceTimelock>(@resil);
        gl.pending_protocol_fee = option::some(PendingProtocolFeeUpdate { new_protocol_fee_bps, execute_after_secs });
        event::emit(ProtocolFeeScheduleCreated {
            scheduled_by: who,
            new_bps: new_protocol_fee_bps,
            execute_after_secs,
            timestamp_secs: now,
        });
    }

    public entry fun execute_protocol_fee_update(executor: &signer) acquires FeeConfig, GovernanceTimelock {
        let now = timestamp::now_seconds();
        let who = signer::address_of(executor);
        let gl = borrow_global_mut<GovernanceTimelock>(@resil);
        assert!(option::is_some(&gl.pending_protocol_fee), errors::governance_no_pending_update());
        let pending = *option::borrow(&gl.pending_protocol_fee);
        assert!(now >= pending.execute_after_secs, errors::governance_timelock_not_ready());
        gl.pending_protocol_fee = option::none();
        let cfg = borrow_global_mut<FeeConfig>(@resil);
        let old = cfg.protocol_fee_bps;
        cfg.protocol_fee_bps = pending.new_protocol_fee_bps;
        event::emit(ProtocolFeeUpdated {
            updated_by: who,
            old_bps: old,
            new_bps: pending.new_protocol_fee_bps,
            timestamp_secs: now,
        });
    }

    public entry fun cancel_protocol_fee_schedule(governance: &signer) acquires FeeConfig, GovernanceTimelock {
        let who = signer::address_of(governance);
        let cfg = borrow_global<FeeConfig>(@resil);
        assert!(who == cfg.admin, errors::fee_not_governance_admin());
        let gl = borrow_global_mut<GovernanceTimelock>(@resil);
        assert!(option::is_some(&gl.pending_protocol_fee), errors::governance_no_pending_update());
        gl.pending_protocol_fee = option::none();
        event::emit(ProtocolFeeScheduleCancelled {
            cancelled_by: who,
            timestamp_secs: timestamp::now_seconds(),
        });
    }

    /// Schedule treasury address change (executable after timelock).
    public entry fun schedule_treasury_update(governance: &signer, new_treasury: address) acquires FeeConfig, GovernanceTimelock {
        let who = signer::address_of(governance);
        let cfg = borrow_global<FeeConfig>(@resil);
        assert!(who == cfg.admin, errors::fee_not_governance_admin());
        assert!(new_treasury != @0x0, errors::governance_treasury_zero());
        let now = timestamp::now_seconds();
        let delay = borrow_global<GovernanceTimelock>(@resil).timelock_delay_secs;
        let execute_after_secs = execute_after_from_now(now, delay);
        let gl = borrow_global_mut<GovernanceTimelock>(@resil);
        gl.pending_treasury = option::some(PendingTreasuryUpdate { new_treasury, execute_after_secs });
        event::emit(TreasuryScheduleCreated {
            scheduled_by: who,
            new_treasury,
            execute_after_secs,
            timestamp_secs: now,
        });
    }

    public entry fun execute_treasury_update(executor: &signer) acquires FeeConfig, GovernanceTimelock {
        let now = timestamp::now_seconds();
        let who = signer::address_of(executor);
        let gl = borrow_global_mut<GovernanceTimelock>(@resil);
        assert!(option::is_some(&gl.pending_treasury), errors::governance_no_pending_update());
        let pending = *option::borrow(&gl.pending_treasury);
        assert!(now >= pending.execute_after_secs, errors::governance_timelock_not_ready());
        gl.pending_treasury = option::none();
        let cfg = borrow_global_mut<FeeConfig>(@resil);
        let old = cfg.treasury;
        cfg.treasury = pending.new_treasury;
        event::emit(TreasuryUpdated {
            updated_by: who,
            old_treasury: old,
            new_treasury: pending.new_treasury,
            timestamp_secs: now,
        });
    }

    public entry fun cancel_treasury_schedule(governance: &signer) acquires FeeConfig, GovernanceTimelock {
        let who = signer::address_of(governance);
        let cfg = borrow_global<FeeConfig>(@resil);
        assert!(who == cfg.admin, errors::fee_not_governance_admin());
        let gl = borrow_global_mut<GovernanceTimelock>(@resil);
        assert!(option::is_some(&gl.pending_treasury), errors::governance_no_pending_update());
        gl.pending_treasury = option::none();
        event::emit(TreasuryScheduleCancelled {
            cancelled_by: who,
            timestamp_secs: timestamp::now_seconds(),
        });
    }

    fun execute_after_from_now(now: u64, delay: u64): u64 {
        let sum = (now as u128) + (delay as u128);
        assert!(sum <= MAX_U64, errors::arithmetic_overflow());
        (sum as u64)
    }

    /// Apply fee on *input* amount: `floor(amount_in * (BPS - fee_bps) / BPS)` (Uniswap-style rounding).
    public fun amount_after_swap_fee(amount_in: u64, fee_bps: u64): u64 {
        assert!(fee_bps <= MAX_SWAP_FEE_BPS, errors::fee_bps_above_max());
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

    #[test_only]
    /// Bypass `friend` visibility for unit tests in this package.
    public fun init_for_test(publisher: &signer, admin: address) {
        let addr = signer::address_of(publisher);
        assert!(addr == @resil, errors::not_authorized_publisher());
        if (!exists<FeeConfig>(addr)) {
            move_to(
                publisher,
                FeeConfig {
                    swap_fee_bps: DEFAULT_SWAP_FEE_BPS,
                    protocol_fee_bps: 0,
                    admin,
                    treasury: admin,
                },
            );
        };
        if (!exists<IsPaused>(addr)) {
            move_to(publisher, IsPaused { paused: false });
        };
        if (!exists<GovernanceTimelock>(addr)) {
            move_to(
                publisher,
                GovernanceTimelock {
                    timelock_delay_secs: DEFAULT_TIMELOCK_DELAY_SECS,
                    pending_swap_fee: option::none(),
                    pending_protocol_fee: option::none(),
                    pending_treasury: option::none(),
                },
            );
        };
    }
}
