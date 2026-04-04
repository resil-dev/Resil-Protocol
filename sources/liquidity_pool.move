/// Resil constant-product AMM (`x * y = k`) liquidity pool.
///
/// # Resource safety
/// - Reserves live only in `Pool::reserve_a` / `reserve_b` as `Coin<...>` (no parallel balance fields).
/// - Swaps and liquidity updates use `coin::merge` / `coin::extract` so token mass is conserved except
///   for explicit `coin::mint` / `coin::burn` of LP tokens via stored capabilities.
///
/// # Fee model
/// - Swap fee is read from `resil::fee::FeeConfig` (default 0.3%, max 1% bps). A slice of the **swap-fee delta**
///   (`in - amount_after_swap_fee`) is skimmed to **`FeeConfig.treasury`** per **`protocol_fee_bps`** (remainder stays for LPs).
/// - Fee is charged on the *input* amount; fee tokens remain in the pool reserves (LPs earn).
///
/// # Parallel execution (Movement block-STM / Aptos Block-STM)
/// - Each pair is a distinct generic resource `Pool<CoinA, CoinB>` stored at `@resil`.
/// - Swaps on disjoint pairs touch disjoint MVCC keys and can execute concurrently.
/// - Canonical ordering (`CoinA` structurally before `CoinB`) ensures at most one pool per asset pair.
///
/// # Flash loans (hot potato)
/// - `FlashLoanReceipt` has **no abilities** — a linear hot potato consumed by `repay_flash_loan` (or
///   `repay_flash_swap`) in the **same transaction** as `flash_loan` / `flash_swap`.
/// - **Premium:** each leg must repay at least `loan + floor(loan * fee_bps / BPS)`; that premium stays in
///   the pool for LPs (same bps as swap fee).
///
/// # Price observer (on-chain TWAP oracle)
/// - `oracle_cumulative_a_in_b` integrates the **spot ratio** `reserve_b / reserve_a` (CoinA priced in CoinB,
///   in raw coin units) over **on-chain seconds** using `u128` math: each update adds
///   `(reserve_b * Δt) / reserve_a` to the cumulative (Uniswap V2–style, no extra fixed-point scale).
/// - **`get_cumulative_price_a_in_b`** returns that accumulator **including** time elapsed since the last
///   pool interaction, plus `timestamp::now_seconds()` for alignment.
/// - **External protocols (decentralized oracle usage):**  
///   1. At time `t1`, call `get_cumulative_price_a_in_b` → `(C1, t1)`.  
///   2. At time `t2`, call again → `(C2, t2)`.  
///   3. **TWAP** of A in B (raw atoms of B per atom of A, averaged over \([t_1,t_2]\)) is  
///      \(\text{TWAP} \approx (C_2 - C_1) / (t_2 - t_1)\).  
///   4. Normalize by **decimals**: human price ≈ `TWAP * 10^(dec_a - dec_b)` if both coins use standard metadata.  
///   5. Manipulation resistance follows the same economics as Uniswap V2 TWAP: cost scales with liquidity and
///      window length; prefer longer windows for high-value decisions.  
///   6. If the cumulative would exceed `u128::MAX`, the on-chain accumulator **saturates** at `u128::MAX` and
///      emits **`OracleSaturated`** (pool remains operational; TWAP deltas become meaningless until migration).
///
/// # Events (`0x1::event` via `aptos_framework::event`)
/// - **`ResilSwapEvent`** — each swap: `sender`, `direction` (1 = A→B, 2 = B→A), `amount_in` / `amount_out` (raw),
///   `reserve_a_after` / `reserve_b_after`, `timestamp_secs`.
/// - **`ResilLiquidityMintEvent`** — each `add_liquidity`: `sender`, `amount_a_in` / `amount_b_in`, `lp_minted`,
///   reserves after, `timestamp_secs`.
/// - **`ResilLiquidityBurnEvent`** — each `remove_liquidity`: `sender`, `lp_burned`, `amount_a_out` / `amount_b_out`,
///   reserves after, `timestamp_secs`.
/// - **Fee module:** `fee::SwapFeeUpdated` / `ProtocolFeeUpdated` include `updated_by` and `timestamp_secs`.
///
/// # Protocol pause
/// - `fee::IsPaused` at `@resil`; **`fee::FeeConfig.admin`** calls `fee::set_protocol_paused`.
/// - While **`fee::protocol_paused()`** is true, **`add_liquidity`**, **`add_liquidity_from_balance`**, and both
///   **`swap_exact_*`** abort with **`errors::protocol_paused()`** (`104`). Remove liquidity, flash loan, and
///   pool creation are unaffected.
///
/// # Gas (swap / liquidity hot paths)
/// - **Single pool borrow:** each of `add_liquidity`, `remove_liquidity`, and `swap_exact_*` uses one
///   `borrow_global_mut<Pool<…>>`; read-only helpers use `borrow_global` only when no mutation follows.
/// - **Event reserves:** after merge/extract, reserve fields for events are computed from the `u64`
///   reserves already loaded plus the known deltas, avoiding extra `coin::value` work (each read walks
///   the `Coin` resource).
/// - **Clock:** `oracle_touch` returns the `timestamp::now_seconds()` it already read so the same value
///   stamps events without a second native clock syscall.

module resil::liquidity_pool {
    use std::signer;
    use std::string;

    use aptos_std::comparator;
    use aptos_std::type_info;

    use aptos_framework::coin::{Self, Coin, BurnCapability, MintCapability};
    use aptos_framework::event;
    use aptos_framework::timestamp;

    use resil::errors;
    use resil::fee;

    /// LP token marker for pair `(CoinA, CoinB)`.
    struct LP<phantom CoinA, phantom CoinB> has drop {}

    // ResilSwapEvent: emitted by swap_exact_* (`aptos_framework::event` / `#[event]`).
    #[event]
    struct ResilSwapEvent has drop, store {
        sender: address,
        /// `1` = CoinA → CoinB, `2` = CoinB → CoinA.
        direction: u8,
        amount_in: u64,
        amount_out: u64,
        /// Input-side coin sent to `fee::treasury` from the swap-fee slice (`protocol_fee_bps` of fee delta).
        protocol_fee_to_treasury: u64,
        reserve_a_after: u64,
        reserve_b_after: u64,
        timestamp_secs: u64,
    }

    // Cumulative TWAP hit `u128::MAX` (saturation); indexers: `errors::oracle_accumulator_saturated_info()`.
    #[event]
    struct OracleSaturated has drop, store {
        timestamp_secs: u64,
    }

    // ResilLiquidityMintEvent: emitted by `add_liquidity` (amounts = raw units added to pool).
    #[event]
    struct ResilLiquidityMintEvent has drop, store {
        sender: address,
        amount_a_in: u64,
        amount_b_in: u64,
        lp_minted: u64,
        reserve_a_after: u64,
        reserve_b_after: u64,
        timestamp_secs: u64,
    }

    // ResilLiquidityBurnEvent: emitted by `remove_liquidity`.
    #[event]
    struct ResilLiquidityBurnEvent has drop, store {
        sender: address,
        lp_burned: u64,
        amount_a_out: u64,
        amount_b_out: u64,
        reserve_a_after: u64,
        reserve_b_after: u64,
        timestamp_secs: u64,
    }

    const SWAP_DIRECTION_A_TO_B: u8 = 1;
    const SWAP_DIRECTION_B_TO_A: u8 = 2;

    /// Hot-potato receipt for flash loans: **no abilities** — cannot be dropped, copied, or stored in
    /// global state; it must be passed into `repay_flash_loan` / `repay_flash_swap` in the same txn.
    struct FlashLoanReceipt<phantom CoinA, phantom CoinB> {
        pool_addr: address,
        loan_a: u64,
        loan_b: u64,
        /// Minimum `Coin<CoinA>` to merge back (principal + premium floor).
        min_repay_a: u64,
        /// Minimum `Coin<CoinB>` to merge back (principal + premium floor).
        min_repay_b: u64,
    }

    /// Pool state: two-sided reserves + LP supply accounting + mint/burn caps for LP.
    struct Pool<phantom CoinA, phantom CoinB> has key {
        reserve_a: Coin<CoinA>,
        reserve_b: Coin<CoinB>,
        mint_cap: MintCapability<LP<CoinA, CoinB>>,
        burn_cap: BurnCapability<LP<CoinA, CoinB>>,
        /// Total LP shares (virtual). Includes `locked_lp` which is not minted to any account.
        total_lp_shares: u128,
        /// Uniswap V2-style minimum liquidity locked from first mint (not circulated).
        locked_lp: u64,
        /// Cumulative \(\int (reserve_b / reserve_a) \, dt\) in raw units (see module doc). `u128` storage.
        oracle_cumulative_a_in_b: u128,
        /// Last `timestamp::now_seconds()` when `oracle_touch` ran with both reserves non-zero (or clock sync).
        oracle_last_timestamp_secs: u64,
    }

    const MINIMUM_LIQUIDITY: u64 = 1000;

    /// Upper bound for casting u128 liquidity math back to `u64` coin amounts.
    const MAX_U64: u128 = 18446744073709551615;

    const MAX_U128: u128 = 340282366920938463463374607431768211455;

    /// Publish fee config. Must be invoked from `@resil` when the package is deployed.
    fun init_module(publisher: &signer) {
        fee::initialize(publisher, signer::address_of(publisher), fee::default_swap_fee_bps());
    }

    /// Returns whether a pool for the canonical pair already exists at `@resil`.
    public fun pool_exists<CoinA, CoinB>(): bool {
        exists<Pool<CoinA, CoinB>>(@resil)
    }

    /// Whether a pool exists at `pool_addr` for this pair type.
    public fun pool_exists_at<CoinA, CoinB>(pool_addr: address): bool {
        exists<Pool<CoinA, CoinB>>(pool_addr)
    }

    /// Create an empty pool for `(CoinA, CoinB)`. `CoinA` must be strictly before `CoinB` in the
    /// Move structural ordering to prevent duplicate `(A,B)` / `(B,A)` pools.
    public entry fun create_pool<CoinA, CoinB>(publisher: &signer) {
        assert!(signer::address_of(publisher) == @resil, errors::not_authorized_publisher());
        assert!(!pool_exists<CoinA, CoinB>(), errors::pool_already_exists());
        let ti_a = type_info::type_of<CoinA>();
        let ti_b = type_info::type_of<CoinB>();
        assert!(
            comparator::is_smaller_than(&comparator::compare(&ti_a, &ti_b)),
            errors::pool_invalid_coin_pair_order(),
        );

        let (burn_cap, freeze_cap, mint_cap) = coin::initialize<LP<CoinA, CoinB>>(
            publisher,
            string::utf8(b"Resil LP"),
            string::utf8(b"RESIL-LP"),
            8,
            true,
        );
        coin::destroy_freeze_cap(freeze_cap);

        move_to(
            publisher,
            Pool<CoinA, CoinB> {
                reserve_a: coin::zero(),
                reserve_b: coin::zero(),
                mint_cap,
                burn_cap,
                total_lp_shares: 0,
                locked_lp: 0,
                oracle_cumulative_a_in_b: 0,
                oracle_last_timestamp_secs: 0,
            },
        );
    }

    /// Register the LP coin store for `user` (required before first LP credit).
    public entry fun register_lp<CoinA, CoinB>(user: &signer) {
        let addr = signer::address_of(user);
        if (!coin::is_account_registered<LP<CoinA, CoinB>>(addr)) {
            coin::register<LP<CoinA, CoinB>>(user);
        };
    }

    /// Convenience: pull `amount_a` / `amount_b` from the signer’s balances and seed the pool.
    /// For scripts and TypeScript SDK demos (`coin::withdraw` + `add_liquidity`).
    public entry fun add_liquidity_from_balance<CoinA, CoinB>(
        user: &signer,
        amount_a: u64,
        amount_b: u64,
    ) acquires Pool {
        assert!(!fee::protocol_paused(), errors::protocol_paused());
        let a = coin::withdraw<CoinA>(user, amount_a);
        let b = coin::withdraw<CoinB>(user, amount_b);
        add_liquidity(user, a, b);
    }

    /// Add liquidity; refunds surplus to `user` so the ratio matches pool reserves (post-first mint).
    /// Deposits minted LP into `user`'s coin store (registers LP store if missing).
    public fun add_liquidity<CoinA, CoinB>(
        user: &signer,
        coin_a: Coin<CoinA>,
        coin_b: Coin<CoinB>,
    ) acquires Pool {
        assert!(!fee::protocol_paused(), errors::protocol_paused());
        let user_addr = signer::address_of(user);
        if (!coin::is_account_registered<LP<CoinA, CoinB>>(user_addr)) {
            coin::register<LP<CoinA, CoinB>>(user);
        };

        let pool = borrow_global_mut<Pool<CoinA, CoinB>>(@resil);
        let amount_a = coin::value(&coin_a);
        let amount_b = coin::value(&coin_b);
        assert!(amount_a > 0 && amount_b > 0, errors::liquidity_amount_zero());

        let reserve_a = coin::value(&pool.reserve_a);
        let reserve_b = coin::value(&pool.reserve_b);
        // Gas: one clock read here; reuse `ts` for mint events (see `oracle_touch` doc).
        let ts = oracle_touch(pool, reserve_a, reserve_b);

        if (pool.total_lp_shares == 0) {
            // First mint: initialize k with full deposit; lock MINIMUM_LIQUIDITY as virtual shares.
            let prod = (amount_a as u128) * (amount_b as u128);
            let s = sqrt_u128(prod);
            assert!(s >= (MINIMUM_LIQUIDITY as u128), errors::liquidity_first_mint_too_small());

            pool.total_lp_shares = s;
            pool.locked_lp = MINIMUM_LIQUIDITY;
            let to_user = s - (MINIMUM_LIQUIDITY as u128);
            assert!(to_user <= MAX_U64, errors::arithmetic_overflow());

            coin::merge(&mut pool.reserve_a, coin_a);
            coin::merge(&mut pool.reserve_b, coin_b);
            let lp_minted = (to_user as u64);
            let lp_coin = coin::mint(lp_minted, &pool.mint_cap);
            coin::deposit(user_addr, lp_coin);
            // Gas: avoid two post-merge `coin::value` reads (each traverses the `Coin` resource);
            // reserves after first mint are exactly pre-oracle values + full deposit.
            let reserve_a_after = reserve_a + amount_a;
            let reserve_b_after = reserve_b + amount_b;
            event::emit(ResilLiquidityMintEvent {
                sender: user_addr,
                amount_a_in: amount_a,
                amount_b_in: amount_b,
                lp_minted,
                reserve_a_after,
                reserve_b_after,
                timestamp_secs: ts,
            });
        } else {
            assert!(reserve_a > 0 && reserve_b > 0, errors::liquidity_reserves_empty());
            let lp_from_a_u128 = ((amount_a as u128) * pool.total_lp_shares) / (reserve_a as u128);
            let lp_from_b_u128 = ((amount_b as u128) * pool.total_lp_shares) / (reserve_b as u128);
            assert!(lp_from_a_u128 <= MAX_U64 && lp_from_b_u128 <= MAX_U64, errors::arithmetic_overflow());
            let lp_from_a = (lp_from_a_u128 as u64);
            let lp_from_b = (lp_from_b_u128 as u64);
            let lp_mint = if (lp_from_a < lp_from_b) {
                lp_from_a
            } else {
                lp_from_b
            };
            assert!(lp_mint > 0, errors::liquidity_insufficient_for_deposit());

            let need_a_u128 = ((lp_mint as u128) * (reserve_a as u128)) / pool.total_lp_shares;
            let need_b_u128 = ((lp_mint as u128) * (reserve_b as u128)) / pool.total_lp_shares;
            assert!(
                need_a_u128 <= (amount_a as u128) && need_b_u128 <= (amount_b as u128),
                errors::liquidity_need_exceeds_deposit(),
            );
            let need_a = (need_a_u128 as u64);
            let need_b = (need_b_u128 as u64);

            coin::merge(&mut pool.reserve_a, coin::extract(&mut coin_a, need_a));
            coin::merge(&mut pool.reserve_b, coin::extract(&mut coin_b, need_b));

            if (coin::value(&coin_a) > 0) {
                coin::deposit(user_addr, coin_a);
            } else {
                coin::destroy_zero(coin_a);
            };
            if (coin::value(&coin_b) > 0) {
                coin::deposit(user_addr, coin_b);
            } else {
                coin::destroy_zero(coin_b);
            };

            pool.total_lp_shares = pool.total_lp_shares + (lp_mint as u128);
            let lp_coin = coin::mint(lp_mint, &pool.mint_cap);
            coin::deposit(user_addr, lp_coin);
            // Gas: same as first-mint branch — derive post-deposit reserves without re-reading `Coin`.
            let reserve_a_after = reserve_a + need_a;
            let reserve_b_after = reserve_b + need_b;
            event::emit(ResilLiquidityMintEvent {
                sender: user_addr,
                amount_a_in: need_a,
                amount_b_in: need_b,
                lp_minted: lp_mint,
                reserve_a_after,
                reserve_b_after,
                timestamp_secs: ts,
            });
        };
    }

    /// Burn LP and withdraw both assets pro-rata. `sender` is recorded on `ResilLiquidityBurnEvent` (tx signer).
    public fun remove_liquidity<CoinA, CoinB>(
        sender: address,
        lp_in: Coin<LP<CoinA, CoinB>>,
    ): (Coin<CoinA>, Coin<CoinB>) acquires Pool {
        let burn_amt = coin::value(&lp_in);
        assert!(burn_amt > 0, errors::liquidity_amount_zero());

        let pool = borrow_global_mut<Pool<CoinA, CoinB>>(@resil);
        let ra = coin::value(&pool.reserve_a);
        let rb = coin::value(&pool.reserve_b);
        assert!(ra > 0 && rb > 0, errors::liquidity_reserves_empty());
        let ts = oracle_touch(pool, ra, rb);

        let out_a_u128 = ((burn_amt as u128) * (ra as u128)) / pool.total_lp_shares;
        let out_b_u128 = ((burn_amt as u128) * (rb as u128)) / pool.total_lp_shares;
        assert!(out_a_u128 <= MAX_U64 && out_b_u128 <= MAX_U64, errors::arithmetic_overflow());
        let out_a = (out_a_u128 as u64);
        let out_b = (out_b_u128 as u64);

        pool.total_lp_shares = pool.total_lp_shares - (burn_amt as u128);
        coin::burn(lp_in, &pool.burn_cap);

        let coin_a_out = coin::extract(&mut pool.reserve_a, out_a);
        let coin_b_out = coin::extract(&mut pool.reserve_b, out_b);
        // Gas: post-extract reserves = pre-burn reserves minus outs; skip two `coin::value` loads.
        let reserve_a_after = ra - out_a;
        let reserve_b_after = rb - out_b;
        event::emit(ResilLiquidityBurnEvent {
            sender,
            lp_burned: burn_amt,
            amount_a_out: out_a,
            amount_b_out: out_b,
            reserve_a_after,
            reserve_b_after,
            timestamp_secs: ts,
        });
        (coin_a_out, coin_b_out)
    }

    /// Swap exact `coin_in` of `CoinA` for `CoinB`. `coin_in` is consumed; fee applied on input.
    /// `sender` is the account attributed in `ResilSwapEvent` (use transaction signer).
    public fun swap_exact_a_for_b<CoinA, CoinB>(
        sender: address,
        coin_in: Coin<CoinA>,
        min_out: u64,
    ): Coin<CoinB> acquires Pool {
        assert!(!fee::protocol_paused(), errors::protocol_paused());
        assert!(min_out > 0, errors::swap_min_out_zero());
        let pool = borrow_global_mut<Pool<CoinA, CoinB>>(@resil);
        let reserve_a = coin::value(&pool.reserve_a);
        let reserve_b = coin::value(&pool.reserve_b);
        assert!(reserve_a > 0 && reserve_b > 0, errors::swap_reserves_empty());
        let ts = oracle_touch(pool, reserve_a, reserve_b);

        let fee_bps = fee::swap_fee_bps();
        let in_amount = coin::value(&coin_in);
        assert!(in_amount > 0, errors::swap_input_zero());
        let amount_after_fee = fee::amount_after_swap_fee(in_amount, fee_bps);
        assert!(amount_after_fee > 0, errors::swap_post_fee_amount_zero());

        let total_fee = in_amount - amount_after_fee;
        let protocol_take = protocol_skim_from_fee_delta(total_fee, fee::protocol_fee_bps());

        let out_b = get_amount_out(amount_after_fee, reserve_a, reserve_b);
        assert!(out_b >= min_out, errors::slippage_too_high());

        coin::merge(&mut pool.reserve_a, coin_in);
        if (protocol_take > 0) {
            let skim_a = coin::extract(&mut pool.reserve_a, protocol_take);
            coin::deposit(fee::treasury(), skim_a);
        };
        let out_coin = coin::extract(&mut pool.reserve_b, out_b);
        let merged_in = in_amount - protocol_take;
        let reserve_a_after = reserve_a + merged_in;
        let reserve_b_after = reserve_b - out_b;
        event::emit(ResilSwapEvent {
            sender,
            direction: SWAP_DIRECTION_A_TO_B,
            amount_in: in_amount,
            amount_out: out_b,
            protocol_fee_to_treasury: protocol_take,
            reserve_a_after,
            reserve_b_after,
            timestamp_secs: ts,
        });
        out_coin
    }

    /// Swap exact `coin_in` of `CoinB` for `CoinA`.
    public fun swap_exact_b_for_a<CoinA, CoinB>(
        sender: address,
        coin_in: Coin<CoinB>,
        min_out: u64,
    ): Coin<CoinA> acquires Pool {
        assert!(!fee::protocol_paused(), errors::protocol_paused());
        assert!(min_out > 0, errors::swap_min_out_zero());
        let pool = borrow_global_mut<Pool<CoinA, CoinB>>(@resil);
        let reserve_a = coin::value(&pool.reserve_a);
        let reserve_b = coin::value(&pool.reserve_b);
        assert!(reserve_a > 0 && reserve_b > 0, errors::swap_reserves_empty());
        let ts = oracle_touch(pool, reserve_a, reserve_b);

        let fee_bps = fee::swap_fee_bps();
        let in_amount = coin::value(&coin_in);
        assert!(in_amount > 0, errors::swap_input_zero());
        let amount_after_fee = fee::amount_after_swap_fee(in_amount, fee_bps);
        assert!(amount_after_fee > 0, errors::swap_post_fee_amount_zero());

        let total_fee = in_amount - amount_after_fee;
        let protocol_take = protocol_skim_from_fee_delta(total_fee, fee::protocol_fee_bps());

        let out_a = get_amount_out(amount_after_fee, reserve_b, reserve_a);
        assert!(out_a >= min_out, errors::slippage_too_high());

        coin::merge(&mut pool.reserve_b, coin_in);
        if (protocol_take > 0) {
            let skim_b = coin::extract(&mut pool.reserve_b, protocol_take);
            coin::deposit(fee::treasury(), skim_b);
        };
        let out_coin = coin::extract(&mut pool.reserve_a, out_a);
        let merged_in = in_amount - protocol_take;
        let reserve_a_after = reserve_a - out_a;
        let reserve_b_after = reserve_b + merged_in;
        event::emit(ResilSwapEvent {
            sender,
            direction: SWAP_DIRECTION_B_TO_A,
            amount_in: in_amount,
            amount_out: out_a,
            protocol_fee_to_treasury: protocol_take,
            reserve_a_after,
            reserve_b_after,
            timestamp_secs: ts,
        });
        out_coin
    }

    /// Withdraw `amount_in` of `CoinA` from `user`, swap to `CoinB`, deposit output (registers `CoinB` store if needed).
    /// Matches SDK / wallet flows; core logic remains in `swap_exact_a_for_b`.
    public entry fun swap_exact_a_for_b_from_balance<CoinA, CoinB>(
        user: &signer,
        amount_in: u64,
        min_out: u64,
    ) acquires Pool {
        assert!(!fee::protocol_paused(), errors::protocol_paused());
        assert!(min_out > 0, errors::swap_min_out_zero());
        let sender = signer::address_of(user);
        if (!coin::is_account_registered<CoinB>(sender)) {
            coin::register<CoinB>(user);
        };
        let coin_in = coin::withdraw<CoinA>(user, amount_in);
        let out: Coin<CoinB> = swap_exact_a_for_b(sender, coin_in, min_out);
        coin::deposit(sender, out);
    }

    /// Withdraw `amount_in` of `CoinB` from `user`, swap to `CoinA`, deposit output (registers `CoinA` store if needed).
    public entry fun swap_exact_b_for_a_from_balance<CoinA, CoinB>(
        user: &signer,
        amount_in: u64,
        min_out: u64,
    ) acquires Pool {
        assert!(!fee::protocol_paused(), errors::protocol_paused());
        assert!(min_out > 0, errors::swap_min_out_zero());
        let sender = signer::address_of(user);
        if (!coin::is_account_registered<CoinA>(sender)) {
            coin::register<CoinA>(user);
        };
        let coin_in = coin::withdraw<CoinB>(user, amount_in);
        let out: Coin<CoinA> = swap_exact_b_for_a(sender, coin_in, min_out);
        coin::deposit(sender, out);
    }

    /// Constant-product output: `dy = y * dx_eff / (x + dx_eff)` with no fee (fee applied before calling).
    public fun get_amount_out(amount_in_after_fee: u64, reserve_in: u64, reserve_out: u64): u64 {
        assert!(reserve_in > 0 && reserve_out > 0, errors::swap_reserves_empty());
        let num = (amount_in_after_fee as u128) * (reserve_out as u128);
        let den = (reserve_in as u128) + (amount_in_after_fee as u128);
        ((num / den) as u64)
    }

    /// Query reserves and LP totals for routers / analytics.
    public fun get_reserves<CoinA, CoinB>(): (u64, u64, u128, u64) acquires Pool {
        let pool = borrow_global<Pool<CoinA, CoinB>>(@resil);
        (
            coin::value(&pool.reserve_a),
            coin::value(&pool.reserve_b),
            pool.total_lp_shares,
            pool.locked_lp,
        )
    }

    #[view]
    public fun get_cumulative_price_a_in_b<CoinA, CoinB>(): (u128, u64) acquires Pool {
        let pool = borrow_global<Pool<CoinA, CoinB>>(@resil);
        let ra = coin::value(&pool.reserve_a);
        let rb = coin::value(&pool.reserve_b);
        let now = timestamp::now_seconds();
        let cum = oracle_cumulative_with_elapsed(
            pool.oracle_cumulative_a_in_b,
            pool.oracle_last_timestamp_secs,
            ra,
            rb,
            now,
        );
        (cum, now)
    }

    /// Advance oracle using **current** reserves (call before mutating reserves). Accumulates
    /// `(reserve_b * Δseconds) / reserve_a` into `oracle_cumulative_a_in_b` (`u128`).
    ///
    /// **Gas:** Returns the single `timestamp::now_seconds()` value used inside this function so callers
    /// can stamp events without a second native clock read (each `now_seconds()` costs execution gas).
    fun oracle_touch<CoinA, CoinB>(
        pool: &mut Pool<CoinA, CoinB>,
        reserve_a: u64,
        reserve_b: u64,
    ): u64 {
        let now = timestamp::now_seconds();
        if (reserve_a == 0 || reserve_b == 0) {
            pool.oracle_last_timestamp_secs = now;
            return now
        };
        if (pool.oracle_last_timestamp_secs == 0) {
            pool.oracle_last_timestamp_secs = now;
            return now
        };
        if (now < pool.oracle_last_timestamp_secs) {
            pool.oracle_last_timestamp_secs = now;
            return now
        };
        let elapsed = now - pool.oracle_last_timestamp_secs;
        if (elapsed == 0) {
            return now
        };
        let inc = (reserve_b as u128) * (elapsed as u128) / (reserve_a as u128);
        let cur = pool.oracle_cumulative_a_in_b;
        if (cur <= MAX_U128 - inc) {
            pool.oracle_cumulative_a_in_b = cur + inc;
        } else {
            pool.oracle_cumulative_a_in_b = MAX_U128;
            event::emit(OracleSaturated { timestamp_secs: now });
        };
        pool.oracle_last_timestamp_secs = now;
        now
    }

    /// Hypothetical cumulative = stored + \((reserve_b/reserve_a) * (now - last_ts)\) without writing pool.
    fun oracle_cumulative_with_elapsed(
        stored: u128,
        last_ts: u64,
        reserve_a: u64,
        reserve_b: u64,
        now: u64,
    ): u128 {
        if (reserve_a == 0 || reserve_b == 0 || last_ts == 0) {
            return stored
        };
        if (now < last_ts) {
            return stored
        };
        let elapsed = now - last_ts;
        let inc = (reserve_b as u128) * (elapsed as u128) / (reserve_a as u128);
        if (stored <= MAX_U128 - inc) {
            stored + inc
        } else {
            MAX_U128
        }
    }

    // --- Flash loan (hot potato) -------------------------------------------------

    /// Borrow `loan_a` / `loan_b` from pool reserves. Returns coins plus a **hot potato** receipt;
    /// caller must invoke `repay_flash_loan` in the **same transaction**. Premium is enforced via
    /// `min_repay_*` on the receipt (same bps as swap fee); excess payment stays in the pool.
    public fun flash_loan<CoinA, CoinB>(
        pool_addr: address,
        loan_a: u64,
        loan_b: u64,
    ): (Coin<CoinA>, Coin<CoinB>, FlashLoanReceipt<CoinA, CoinB>) acquires Pool {
        flash_borrow_impl(pool_addr, loan_a, loan_b)
    }

    /// Backward-compatible name for `flash_loan` (identical behavior).
    public fun flash_swap<CoinA, CoinB>(
        pool_addr: address,
        loan_a: u64,
        loan_b: u64,
    ): (Coin<CoinA>, Coin<CoinB>, FlashLoanReceipt<CoinA, CoinB>) acquires Pool {
        flash_borrow_impl(pool_addr, loan_a, loan_b)
    }

    fun flash_borrow_impl<CoinA, CoinB>(
        pool_addr: address,
        loan_a: u64,
        loan_b: u64,
    ): (Coin<CoinA>, Coin<CoinB>, FlashLoanReceipt<CoinA, CoinB>) acquires Pool {
        assert!(pool_exists_at<CoinA, CoinB>(pool_addr), errors::pool_not_found());
        assert!(loan_a > 0 || loan_b > 0, errors::flash_loan_zero());

        let pool = borrow_global_mut<Pool<CoinA, CoinB>>(pool_addr);
        let ra = coin::value(&pool.reserve_a);
        let rb = coin::value(&pool.reserve_b);
        assert!(ra >= loan_a && rb >= loan_b, errors::flash_insufficient_reserves());
        assert!(ra > 0 && rb > 0, errors::swap_reserves_empty());
        let _ = oracle_touch(pool, ra, rb);

        let fee_bps = fee::swap_fee_bps();
        let min_repay_a = flash_min_repay(loan_a, fee_bps);
        let min_repay_b = flash_min_repay(loan_b, fee_bps);

        let out_a = if (loan_a > 0) {
            coin::extract(&mut pool.reserve_a, loan_a)
        } else {
            coin::zero<CoinA>()
        };
        let out_b = if (loan_b > 0) {
            coin::extract(&mut pool.reserve_b, loan_b)
        } else {
            coin::zero<CoinB>()
        };

        let receipt = FlashLoanReceipt<CoinA, CoinB> {
            pool_addr,
            loan_a,
            loan_b,
            min_repay_a,
            min_repay_b,
        };

        (out_a, out_b, receipt)
    }

    /// Repay flash loan with **at least** `min_repay_*` per leg; consumes the hot potato. Principal
    /// restores liquidity; premium (`payment - loan` at least `min_repay - loan`) remains in reserves.
    public fun repay_flash_loan<CoinA, CoinB>(
        payment_a: Coin<CoinA>,
        payment_b: Coin<CoinB>,
        receipt: FlashLoanReceipt<CoinA, CoinB>,
    ) acquires Pool {
        repay_flash_impl(payment_a, payment_b, receipt)
    }

    /// Backward-compatible name for `repay_flash_loan`.
    public fun repay_flash_swap<CoinA, CoinB>(
        payment_a: Coin<CoinA>,
        payment_b: Coin<CoinB>,
        receipt: FlashLoanReceipt<CoinA, CoinB>,
    ) acquires Pool {
        repay_flash_impl(payment_a, payment_b, receipt)
    }

    fun repay_flash_impl<CoinA, CoinB>(
        payment_a: Coin<CoinA>,
        payment_b: Coin<CoinB>,
        receipt: FlashLoanReceipt<CoinA, CoinB>,
    ) acquires Pool {
        let FlashLoanReceipt {
            pool_addr,
            loan_a: _,
            loan_b: _,
            min_repay_a,
            min_repay_b,
        } = receipt;

        assert!(pool_exists_at<CoinA, CoinB>(pool_addr), errors::pool_not_found());
        assert!(coin::value(&payment_a) >= min_repay_a, errors::flash_repay_too_low());
        assert!(coin::value(&payment_b) >= min_repay_b, errors::flash_repay_too_low());

        let pool = borrow_global_mut<Pool<CoinA, CoinB>>(pool_addr);
        let ra = coin::value(&pool.reserve_a);
        let rb = coin::value(&pool.reserve_b);
        let _ = oracle_touch(pool, ra, rb);
        coin::merge(&mut pool.reserve_a, payment_a);
        coin::merge(&mut pool.reserve_b, payment_b);
    }

    /// Minimum repayment: `loan + premium`; if `fee_bps > 0`, premium is at least **1 wei** (no free flash on dust).
    fun flash_min_repay(loan: u64, fee_bps: u64): u64 {
        if (loan == 0) {
            return 0
        };
        let bps = (fee::bps_denominator() as u128);
        let f = (fee_bps as u128);
        let fee_amt = if (f == 0) {
            0u128
        } else {
            let raw = ((loan as u128) * f) / bps;
            if (raw < 1) {
                1u128
            } else {
                raw
            }
        };
        let total = (loan as u128) + fee_amt;
        assert!(total <= MAX_U64, errors::flash_min_repay_overflow());
        (total as u64)
    }

    /// Portion of the swap-fee delta (`in - amount_after_swap_fee`) sent to treasury, in bps of that delta.
    fun protocol_skim_from_fee_delta(fee_delta: u64, protocol_fee_bps: u64): u64 {
        if (fee_delta == 0 || protocol_fee_bps == 0) {
            return 0
        };
        let bps = (fee::bps_denominator() as u128);
        let t = ((fee_delta as u128) * (protocol_fee_bps as u128)) / bps;
        if (t >= (fee_delta as u128)) {
            fee_delta
        } else {
            (t as u64)
        }
    }

    fun sqrt_u128(y: u128): u128 {
        if (y < 2) {
            return y
        };
        let z = y;
        let x = y / 2 + 1;
        while (x < z) {
            z = x;
            x = (y / x + x) / 2;
        };
        z
    }

    // -------------------------------------------------------------------------
    // Move Prover — flash loan / repay (`aptos move prove`; Z3 + Boogie, set BOOGIE_EXE).
    // `requires pool_addr == @resil` / `receipt.pool_addr == @resil` narrow proof to the canonical pool.
    // -------------------------------------------------------------------------
    spec module {
        pragma verify = false;
    }

    spec flash_borrow_impl {
        pragma aborts_if_is_partial;
        requires pool_addr == @resil;
        aborts_if !exists<fee::FeeConfig>(@resil);
        aborts_if !exists<Pool<CoinA, CoinB>>(@resil);
        aborts_if loan_a == 0 && loan_b == 0;

        ensures result_3.pool_addr == pool_addr;
        ensures result_3.loan_a == loan_a;
        ensures result_3.loan_b == loan_b;
    }

    spec flash_loan {
        pragma aborts_if_is_partial;
        requires pool_addr == @resil;
    }

    spec flash_swap {
        pragma aborts_if_is_partial;
        requires pool_addr == @resil;
    }

    /// **(1)** Each reserve after repay is at least **post-borrow + min_repay** on that leg (principal
    /// + premium floor merged back). **(2)** Equivalently `>= pre_loan + (min_repay - loan)` since
    /// post-borrow = pre_loan - loan; the premium stays in the pool for LPs.
    spec repay_flash_impl {
        pragma aborts_if_is_partial;
        requires receipt.pool_addr == @resil;
        requires exists<Pool<CoinA, CoinB>>(@resil);
        requires payment_a.value >= receipt.min_repay_a;
        requires payment_b.value >= receipt.min_repay_b;

        ensures global<Pool<CoinA, CoinB>>(@resil).reserve_a.value
            >= old(global<Pool<CoinA, CoinB>>(@resil).reserve_a.value) + receipt.min_repay_a;
        ensures global<Pool<CoinA, CoinB>>(@resil).reserve_b.value
            >= old(global<Pool<CoinA, CoinB>>(@resil).reserve_b.value) + receipt.min_repay_b;
    }

    spec repay_flash_loan {
        pragma aborts_if_is_partial;
        requires receipt.pool_addr == @resil;
    }

    spec repay_flash_swap {
        pragma aborts_if_is_partial;
        requires receipt.pool_addr == @resil;
    }
}

