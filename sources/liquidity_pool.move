/// Resil constant-product AMM (`x * y = k`) liquidity pool.
///
/// # Resource safety
/// - Reserves live only in `Pool::reserve_a` / `reserve_b` as `Coin<...>` (no parallel balance fields).
/// - Swaps and liquidity updates use `coin::merge` / `coin::extract` so token mass is conserved except
///   for explicit `coin::mint` / `coin::burn` of LP tokens via stored capabilities.
///
/// # Fee model
/// - Swap fee is read from `resil::fee::FeeConfig` (default 0.3%) so governance can retune fees.
/// - Fee is charged on the *input* amount; fee tokens remain in the pool reserves (LPs earn).
///
/// # Parallel execution (Movement block-STM / Aptos Block-STM)
/// - Each pair is a distinct generic resource `Pool<CoinA, CoinB>` stored at `@resil`.
/// - Swaps on disjoint pairs touch disjoint MVCC keys and can execute concurrently.
/// - Canonical ordering (`CoinA` structurally before `CoinB`) ensures at most one pool per asset pair.
///
/// # Flash swaps (hot potato)
/// - `FlashLoanReceipt` has **no abilities** — it is a linear “hot potato” that must be consumed by
///   `repay_flash_swap` in the **same transaction** as `flash_swap` (via a composed script / programmable txn).
/// - Fee uses `fee::swap_fee_bps()`; minimum repayment per side is `loan + floor(loan * fee_bps / BPS)`.

module resil::liquidity_pool {
    use std::signer;
    use std::string;

    use aptos_std::comparator;

    use aptos_framework::coin::{Self, Coin, BurnCapability, MintCapability};

    use resil::fee;

    /// LP token marker for pair `(CoinA, CoinB)`.
    struct LP<phantom CoinA, phantom CoinB> has drop {}

    /// Flash-swap linear token: **no `drop`, `copy`, `store`, or `key`**. Cannot be persisted or forgotten;
    /// integrators must thread it into `repay_flash_swap` in the same transaction.
    struct FlashLoanReceipt<phantom CoinA, phantom CoinB> {
        pool_addr: address,
        loan_a: u64,
        loan_b: u64,
        min_repay_a: u64,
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
    }

    const MINIMUM_LIQUIDITY: u64 = 1000;

    /// Upper bound for casting u128 liquidity math back to `u64` coin amounts.
    const MAX_U64: u128 = 18446744073709551615;

    const E_NOT_PUBLISHER: u64 = 1;
    const E_POOL_EXISTS: u64 = 2;
    const E_INVALID_PAIR_ORDER: u64 = 3;
    const E_ZERO_AMOUNT: u64 = 4;
    const E_INSUFFICIENT_LIQUIDITY: u64 = 5;
    const E_SLIPPAGE: u64 = 6;
    const E_OVERFLOW: u64 = 7;
    const E_ZERO_RESERVES: u64 = 8;
    const E_FIRST_MINT_TOO_SMALL: u64 = 9;
    /// No `Pool<CoinA, CoinB>` at the provided address (flash path).
    const E_POOL_NOT_FOUND_AT_ADDRESS: u64 = 10;
    /// Both `loan_a` and `loan_b` are zero.
    const E_FLASH_ZERO_LOAN: u64 = 11;
    /// Repayment `Coin` value below required `loan + fee` for at least one side.
    const E_INSUFFICIENT_REPAYMENT: u64 = 12;
    /// Principal + flash fee overflow when computing minimum repayment.
    const E_FLASH_REPAY_OVERFLOW: u64 = 13;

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
        assert!(signer::address_of(publisher) == @resil, E_NOT_PUBLISHER);
        assert!(!pool_exists<CoinA, CoinB>(), E_POOL_EXISTS);
        assert!(
            comparator::is_smaller_than(&comparator::compare_typed_locations<CoinA, CoinB>()),
            E_INVALID_PAIR_ORDER,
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
        let user_addr = signer::address_of(user);
        if (!coin::is_account_registered<LP<CoinA, CoinB>>(user_addr)) {
            coin::register<LP<CoinA, CoinB>>(user);
        };

        let pool = borrow_global_mut<Pool<CoinA, CoinB>>(@resil);
        let amount_a = coin::value(&coin_a);
        let amount_b = coin::value(&coin_b);
        assert!(amount_a > 0 && amount_b > 0, E_ZERO_AMOUNT);

        let reserve_a = coin::value(&pool.reserve_a);
        let reserve_b = coin::value(&pool.reserve_b);

        if (pool.total_lp_shares == 0) {
            // First mint: initialize k with full deposit; lock MINIMUM_LIQUIDITY as virtual shares.
            let prod = (amount_a as u128) * (amount_b as u128);
            let s = sqrt_u128(prod);
            assert!(s >= (MINIMUM_LIQUIDITY as u128), E_FIRST_MINT_TOO_SMALL);

            pool.total_lp_shares = s;
            pool.locked_lp = MINIMUM_LIQUIDITY;
            let to_user = s - (MINIMUM_LIQUIDITY as u128);
            assert!(to_user <= MAX_U64, E_OVERFLOW);

            coin::merge(&mut pool.reserve_a, coin_a);
            coin::merge(&mut pool.reserve_b, coin_b);
            let lp_coin = coin::mint((to_user as u64), &pool.mint_cap);
            coin::deposit(user_addr, lp_coin);
        } else {
            assert!(reserve_a > 0 && reserve_b > 0, E_ZERO_RESERVES);
            let lp_from_a_u128 = ((amount_a as u128) * pool.total_lp_shares) / (reserve_a as u128);
            let lp_from_b_u128 = ((amount_b as u128) * pool.total_lp_shares) / (reserve_b as u128);
            assert!(lp_from_a_u128 <= MAX_U64 && lp_from_b_u128 <= MAX_U64, E_OVERFLOW);
            let lp_from_a = (lp_from_a_u128 as u64);
            let lp_from_b = (lp_from_b_u128 as u64);
            let lp_mint = if (lp_from_a < lp_from_b) {
                lp_from_a
            } else {
                lp_from_b
            };
            assert!(lp_mint > 0, E_INSUFFICIENT_LIQUIDITY);

            let need_a_u128 = ((lp_mint as u128) * (reserve_a as u128)) / pool.total_lp_shares;
            let need_b_u128 = ((lp_mint as u128) * (reserve_b as u128)) / pool.total_lp_shares;
            assert!(need_a_u128 <= (amount_a as u128) && need_b_u128 <= (amount_b as u128), E_OVERFLOW);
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
        };
    }

    /// Burn LP and withdraw both assets pro-rata.
    public fun remove_liquidity<CoinA, CoinB>(
        lp_in: Coin<LP<CoinA, CoinB>>,
    ): (Coin<CoinA>, Coin<CoinB>) acquires Pool {
        let burn_amt = coin::value(&lp_in);
        assert!(burn_amt > 0, E_ZERO_AMOUNT);

        let pool = borrow_global_mut<Pool<CoinA, CoinB>>(@resil);
        let ra = coin::value(&pool.reserve_a);
        let rb = coin::value(&pool.reserve_b);
        assert!(ra > 0 && rb > 0, E_ZERO_RESERVES);

        let out_a_u128 = ((burn_amt as u128) * (ra as u128)) / pool.total_lp_shares;
        let out_b_u128 = ((burn_amt as u128) * (rb as u128)) / pool.total_lp_shares;
        assert!(out_a_u128 <= MAX_U64 && out_b_u128 <= MAX_U64, E_OVERFLOW);
        let out_a = (out_a_u128 as u64);
        let out_b = (out_b_u128 as u64);

        pool.total_lp_shares = pool.total_lp_shares - (burn_amt as u128);
        coin::burn(lp_in, &pool.burn_cap);

        (
            coin::extract(&mut pool.reserve_a, out_a),
            coin::extract(&mut pool.reserve_b, out_b),
        )
    }

    /// Swap exact `coin_in` of `CoinA` for `CoinB`. `coin_in` is consumed; fee applied on input.
    public fun swap_exact_a_for_b<CoinA, CoinB>(
        coin_in: Coin<CoinA>,
        min_out: u64,
    ): Coin<CoinB> acquires Pool {
        let pool = borrow_global_mut<Pool<CoinA, CoinB>>(@resil);
        let reserve_a = coin::value(&pool.reserve_a);
        let reserve_b = coin::value(&pool.reserve_b);
        assert!(reserve_a > 0 && reserve_b > 0, E_ZERO_RESERVES);

        let fee_bps = fee::swap_fee_bps();
        let in_amount = coin::value(&coin_in);
        assert!(in_amount > 0, E_ZERO_AMOUNT);
        let amount_after_fee = fee::amount_after_swap_fee(in_amount, fee_bps);
        assert!(amount_after_fee > 0, E_INSUFFICIENT_LIQUIDITY);

        let out_b = get_amount_out(amount_after_fee, reserve_a, reserve_b);
        assert!(out_b >= min_out, E_SLIPPAGE);

        coin::merge(&mut pool.reserve_a, coin_in);
        coin::extract(&mut pool.reserve_b, out_b)
    }

    /// Swap exact `coin_in` of `CoinB` for `CoinA`.
    public fun swap_exact_b_for_a<CoinA, CoinB>(
        coin_in: Coin<CoinB>,
        min_out: u64,
    ): Coin<CoinA> acquires Pool {
        let pool = borrow_global_mut<Pool<CoinA, CoinB>>(@resil);
        let reserve_a = coin::value(&pool.reserve_a);
        let reserve_b = coin::value(&pool.reserve_b);
        assert!(reserve_a > 0 && reserve_b > 0, E_ZERO_RESERVES);

        let fee_bps = fee::swap_fee_bps();
        let in_amount = coin::value(&coin_in);
        assert!(in_amount > 0, E_ZERO_AMOUNT);
        let amount_after_fee = fee::amount_after_swap_fee(in_amount, fee_bps);
        assert!(amount_after_fee > 0, E_INSUFFICIENT_LIQUIDITY);

        let out_a = get_amount_out(amount_after_fee, reserve_b, reserve_a);
        assert!(out_a >= min_out, E_SLIPPAGE);

        coin::merge(&mut pool.reserve_b, coin_in);
        coin::extract(&mut pool.reserve_a, out_a)
    }

    /// Constant-product output: `dy = y * dx_eff / (x + dx_eff)` with no fee (fee applied before calling).
    public fun get_amount_out(amount_in_after_fee: u64, reserve_in: u64, reserve_out: u64): u64 {
        assert!(reserve_in > 0 && reserve_out > 0, E_ZERO_RESERVES);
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

    // --- Flash swap (hot potato) -------------------------------------------------

    /// Borrow `loan_a` and `loan_b` from the pool reserves. Returns withdrawn coins plus a linear
    /// `FlashLoanReceipt` that **must** be consumed by `repay_flash_swap` in the same transaction.
    /// Fee schedule: same bps as swaps; minimum repayment per side = `loan + floor(loan * fee_bps / BPS_DENOM)`.
    public fun flash_swap<CoinA, CoinB>(
        pool_addr: address,
        loan_a: u64,
        loan_b: u64,
    ): (Coin<CoinA>, Coin<CoinB>, FlashLoanReceipt<CoinA, CoinB>) acquires Pool {
        assert!(pool_exists_at<CoinA, CoinB>(pool_addr), E_POOL_NOT_FOUND_AT_ADDRESS);
        assert!(loan_a > 0 || loan_b > 0, E_FLASH_ZERO_LOAN);

        let pool = borrow_global_mut<Pool<CoinA, CoinB>>(pool_addr);
        let ra = coin::value(&pool.reserve_a);
        let rb = coin::value(&pool.reserve_b);
        assert!(ra >= loan_a && rb >= loan_b, E_INSUFFICIENT_LIQUIDITY);
        assert!(ra > 0 && rb > 0, E_ZERO_RESERVES);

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

    /// Return flash assets plus fee; consumes `receipt` (destroys hot potato) and merges payments into reserves.
    public fun repay_flash_swap<CoinA, CoinB>(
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

        assert!(pool_exists_at<CoinA, CoinB>(pool_addr), E_POOL_NOT_FOUND_AT_ADDRESS);
        assert!(coin::value(&payment_a) >= min_repay_a, E_INSUFFICIENT_REPAYMENT);
        assert!(coin::value(&payment_b) >= min_repay_b, E_INSUFFICIENT_REPAYMENT);

        let pool = borrow_global_mut<Pool<CoinA, CoinB>>(pool_addr);
        coin::merge(&mut pool.reserve_a, payment_a);
        coin::merge(&mut pool.reserve_b, payment_b);
    }

    /// Minimum amount to repay for a borrowed side: `loan + floor(loan * fee_bps / BPS)`.
    fun flash_min_repay(loan: u64, fee_bps: u64): u64 {
        if (loan == 0) {
            return 0
        };
        let bps = (fee::bps_denominator() as u128);
        let f = (fee_bps as u128);
        let fee_amt = ((loan as u128) * f) / bps;
        let total = (loan as u128) + fee_amt;
        assert!(total <= MAX_U64, E_FLASH_REPAY_OVERFLOW);
        (total as u64)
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
    // Move Prover scaffolding — set `pragma verify = true` when invariants are complete.
    // -------------------------------------------------------------------------
    spec module {
        pragma verify = false;
        pragma aborts_if_is_strict = false;
    }

    /// `dy = floor(y * dx_eff / (x + dx_eff))` with `dx_eff` the fee-adjusted input.
    spec get_amount_out {
        pragma aborts_if_is_partial;
        aborts_if reserve_in == 0 || reserve_out == 0;
        ensures result.to_int().mul(reserve_in.to_int().add(amount_in_after_fee.to_int()))
            <= amount_in_after_fee.to_int().mul(reserve_out.to_int());
        ensures result.to_int() <= reserve_out.to_int();
    }
}

