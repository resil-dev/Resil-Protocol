/// Centralized **abort codes** for Resil Protocol (grant / audit / client mapping).
///
/// Constants are module-private in Move; each code is exposed via a `public fun …(): u64` so other
/// modules can pass stable values to `assert!`. Off-chain, map the numeric `u64` (100, 101, …) to
/// these function names / doc labels.
///
/// **Ranges (by hundreds)**  
/// - `1xx` publisher / fee config / governance timelock / treasury  
/// - `2xx` pool lifecycle  
/// - `3xx` liquidity (add / remove)  
/// - `4xx` swap + quote math  
/// - `5xx` flash loans  
/// - `6xx` arithmetic / casting  
/// - `7xx` test utilities  
/// - `8xx` price oracle (cumulative TWAP accumulator)  
module resil::errors {
    // =========================================================================
    // 1xx — Package publisher (@resil) & fee configuration
    // =========================================================================

    const E_NOT_AUTHORIZED_PUBLISHER: u64 = 100;
    const E_FEE_CONFIG_ALREADY_INITIALIZED: u64 = 101;
    const E_FEE_BPS_ABOVE_MAX: u64 = 102;
    const E_FEE_NOT_GOVERNANCE_ADMIN: u64 = 103;
    const E_PROTOCOL_PAUSED: u64 = 104;
    const E_GOVERNANCE_TIMELOCK_NOT_READY: u64 = 105;
    const E_GOVERNANCE_NO_PENDING_UPDATE: u64 = 106;
    const E_GOVERNANCE_TIMELOCK_DELAY_OUT_OF_RANGE: u64 = 107;
    const E_GOVERNANCE_TREASURY_ZERO: u64 = 108;

    /// Action requires the signer to be the protocol package address `@resil`.
    public fun not_authorized_publisher(): u64 { E_NOT_AUTHORIZED_PUBLISHER }

    /// `FeeConfig` already exists at the publisher account (double `initialize`).
    public fun fee_config_already_initialized(): u64 { E_FEE_CONFIG_ALREADY_INITIALIZED }

    /// Fee bps exceeds the governance hard cap (`fee::max_governable_fee_bps`, 1%).
    public fun fee_bps_above_max(): u64 { E_FEE_BPS_ABOVE_MAX }

    /// `FeeConfig.admin`-gated calls: schedule/cancel/timelock/delay; not `execute_*` (permissionless after ETA).
    public fun fee_not_governance_admin(): u64 { E_FEE_NOT_GOVERNANCE_ADMIN }

    /// Swaps and add-liquidity are disabled while `fee::IsPaused.paused` is true.
    public fun protocol_paused(): u64 { E_PROTOCOL_PAUSED }

    /// Timelock: `execute_*` called before `execute_after_secs` (on-chain seconds).
    public fun governance_timelock_not_ready(): u64 { E_GOVERNANCE_TIMELOCK_NOT_READY }

    /// Timelock: no pending update of this kind to execute or cancel.
    public fun governance_no_pending_update(): u64 { E_GOVERNANCE_NO_PENDING_UPDATE }

    /// `set_timelock_delay_secs` value outside `[min_timelock_delay_secs, max_timelock_delay_secs]`.
    public fun governance_timelock_delay_out_of_range(): u64 { E_GOVERNANCE_TIMELOCK_DELAY_OUT_OF_RANGE }

    /// `schedule_treasury_update` rejected `@0x0` as treasury.
    public fun governance_treasury_zero(): u64 { E_GOVERNANCE_TREASURY_ZERO }

    // =========================================================================
    // 2xx — Pool lifecycle
    // =========================================================================

    const E_POOL_ALREADY_EXISTS: u64 = 200;
    const E_POOL_INVALID_COIN_PAIR_ORDER: u64 = 201;
    const E_POOL_NOT_FOUND: u64 = 202;

    /// A pool for this canonical pair already exists at `@resil`.
    public fun pool_already_exists(): u64 { E_POOL_ALREADY_EXISTS }

    /// `CoinA` must be strictly before `CoinB` in structural ordering (no duplicate reversed pair).
    public fun pool_invalid_coin_pair_order(): u64 { E_POOL_INVALID_COIN_PAIR_ORDER }

    /// No `Pool<CoinA, CoinB>` resource at the requested address (flash / repay paths).
    public fun pool_not_found(): u64 { E_POOL_NOT_FOUND }

    // =========================================================================
    // 3xx — Liquidity add / remove
    // =========================================================================

    const E_LIQUIDITY_AMOUNT_ZERO: u64 = 300;
    const E_LIQUIDITY_RESERVES_EMPTY: u64 = 301;
    const E_LIQUIDITY_INSUFFICIENT_FOR_DEPOSIT: u64 = 302;
    const E_LIQUIDITY_FIRST_MINT_TOO_SMALL: u64 = 303;
    const E_LIQUIDITY_NEED_EXCEEDS_DEPOSIT: u64 = 304;

    /// Deposit or LP burn amount is zero where a positive amount is required.
    public fun liquidity_amount_zero(): u64 { E_LIQUIDITY_AMOUNT_ZERO }

    /// Pool reserves are zero when proportional add/remove requires non-zero reserves.
    public fun liquidity_reserves_empty(): u64 { E_LIQUIDITY_RESERVES_EMPTY }

    /// Computed LP mint is zero (deposit too small relative to pool ratio).
    public fun liquidity_insufficient_for_deposit(): u64 { E_LIQUIDITY_INSUFFICIENT_FOR_DEPOSIT }

    /// First mint: `sqrt(amount_a * amount_b)` below minimum liquidity anti-inflation floor.
    public fun liquidity_first_mint_too_small(): u64 { E_LIQUIDITY_FIRST_MINT_TOO_SMALL }

    /// Computed token need from LP mint exceeds user’s supplied coin (rounding / invariant).
    public fun liquidity_need_exceeds_deposit(): u64 { E_LIQUIDITY_NEED_EXCEEDS_DEPOSIT }

    // =========================================================================
    // 4xx — Swaps & `get_amount_out`
    // =========================================================================

    const E_SWAP_RESERVES_EMPTY: u64 = 400;
    const E_SWAP_INPUT_ZERO: u64 = 401;
    const E_SWAP_POST_FEE_AMOUNT_ZERO: u64 = 402;
    const E_SLIPPAGE_TOO_HIGH: u64 = 403;
    const E_SWAP_MIN_OUT_ZERO: u64 = 404;

    /// Reserves on the relevant leg are zero (cannot quote or swap).
    public fun swap_reserves_empty(): u64 { E_SWAP_RESERVES_EMPTY }

    /// Swap input `Coin` has zero value.
    public fun swap_input_zero(): u64 { E_SWAP_INPUT_ZERO }

    /// After fee, tradable input rounds to zero (dust / fee too large for amount).
    public fun swap_post_fee_amount_zero(): u64 { E_SWAP_POST_FEE_AMOUNT_ZERO }

    /// Executed output is below user `min_out` (slippage bound).
    public fun slippage_too_high(): u64 { E_SLIPPAGE_TOO_HIGH }

    /// `min_out` must be positive (guards zero-output swaps from bad routers / UX).
    public fun swap_min_out_zero(): u64 { E_SWAP_MIN_OUT_ZERO }

    // =========================================================================
    // 5xx — Flash swap (hot potato)
    // =========================================================================

    const E_FLASH_LOAN_ZERO: u64 = 500;
    const E_FLASH_REPAY_TOO_LOW: u64 = 501;
    const E_FLASH_MIN_REPAY_OVERFLOW: u64 = 502;
    const E_FLASH_INSUFFICIENT_RESERVES: u64 = 503;

    /// Both flash loan amounts are zero.
    public fun flash_loan_zero(): u64 { E_FLASH_LOAN_ZERO }

    /// Repayment coin value below `loan + fee` encoded in `FlashLoanReceipt`.
    public fun flash_repay_too_low(): u64 { E_FLASH_REPAY_TOO_LOW }

    /// `loan + flash_fee` does not fit in `u64`.
    public fun flash_min_repay_overflow(): u64 { E_FLASH_MIN_REPAY_OVERFLOW }

    /// Requested flash amount exceeds pool reserve on a leg.
    public fun flash_insufficient_reserves(): u64 { E_FLASH_INSUFFICIENT_RESERVES }

    // =========================================================================
    // 6xx — Arithmetic & bounds
    // =========================================================================

    const E_ARITHMETIC_OVERFLOW: u64 = 600;

    /// u128 → u64 cast, LP share math, or merge would exceed `u64::MAX`.
    public fun arithmetic_overflow(): u64 { E_ARITHMETIC_OVERFLOW }

    // =========================================================================
    // 7xx — Test-only utilities (`test_utils`)
    // =========================================================================

    const E_TEST_MINT_AMOUNT_ZERO: u64 = 700;

    /// Demo mint amount must be positive.
    public fun test_mint_amount_zero(): u64 { E_TEST_MINT_AMOUNT_ZERO }

    // =========================================================================
    // 8xx — Price oracle (cumulative TWAP accumulator)
    // =========================================================================

    const E_ORACLE_CUMULATIVE_OVERFLOW: u64 = 800;
    /// Emitted as an event when the accumulator saturates; swaps no longer abort on overflow (see `OracleSaturated`).
    const E_ORACLE_ACCUMULATOR_SATURATED_INFO: u64 = 801;

    /// Legacy: accumulator updates used to abort with this code; prefer saturation + `OracleSaturated` event.
    public fun oracle_cumulative_overflow(): u64 { E_ORACLE_CUMULATIVE_OVERFLOW }

    /// Off-chain / indexer mapping when `OracleSaturated` fires (no transaction abort).
    public fun oracle_accumulator_saturated_info(): u64 { E_ORACLE_ACCUMULATOR_SATURATED_INFO }
}
