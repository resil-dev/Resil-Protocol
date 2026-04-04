/// Test-only dummy assets for Movement M2 testnet demos and integration tests.
///
/// **Security:** Mint entrypoints are gated to `@resil` (the package publisher). Do not deploy this
/// module to mainnet as-is if you require stricter token policy—replace with bridged assets or a
/// governed minter instead.
///
/// **Initialization:** `init_module` registers `FakeBTC` (8 decimals) and `FakeUSDT` (6 decimals)
/// and stores mint/burn capabilities under the publisher account. Runs automatically when the
/// package is published with named address `resil = <publisher>`.
module resil::test_utils {
    use std::signer;
    use std::string;

    use aptos_framework::coin::{Self, BurnCapability, MintCapability};

    use resil::errors;

    /// Synthetic BTC-style asset for pool testing.
    struct FakeBTC has drop {}

    /// Synthetic stablecoin-style asset for pool testing.
    struct FakeUSDT has drop {}

    /// Capabilities for demo mint/burn. Stored at `@resil`.
    struct DummyCaps has key {
        btc_mint: MintCapability<FakeBTC>,
        btc_burn: BurnCapability<FakeBTC>,
        usdt_mint: MintCapability<FakeUSDT>,
        usdt_burn: BurnCapability<FakeUSDT>,
    }

    fun init_module(publisher: &signer) {
        let addr = signer::address_of(publisher);
        assert!(addr == @resil, errors::not_authorized_publisher());

        let (btc_burn, btc_freeze, btc_mint) = coin::initialize<FakeBTC>(
            publisher,
            string::utf8(b"Fake BTC"),
            string::utf8(b"fBTC"),
            8,
            true,
        );
        coin::destroy_freeze_cap(btc_freeze);

        let (usdt_burn, usdt_freeze, usdt_mint) = coin::initialize<FakeUSDT>(
            publisher,
            string::utf8(b"Fake USDT"),
            string::utf8(b"fUSDT"),
            6,
            true,
        );
        coin::destroy_freeze_cap(usdt_freeze);

        move_to(
            publisher,
            DummyCaps { btc_mint, btc_burn, usdt_mint, usdt_burn },
        );
    }

    /// Register both dummy coin stores on `user` (required before first deposit).
    public entry fun register_fake_coins(user: &signer) {
        if (!coin::is_account_registered<FakeBTC>(signer::address_of(user))) {
            coin::register<FakeBTC>(user);
        };
        if (!coin::is_account_registered<FakeUSDT>(signer::address_of(user))) {
            coin::register<FakeUSDT>(user);
        };
    }

    /// Mint `FakeBTC` to `recipient` (must already have registered coin store). Caller must be `@resil`.
    public entry fun mint_fake_btc(admin: &signer, recipient: address, amount: u64) acquires DummyCaps {
        assert!(signer::address_of(admin) == @resil, errors::not_authorized_publisher());
        assert!(amount > 0, errors::test_mint_amount_zero());
        let caps = borrow_global<DummyCaps>(@resil);
        let c = coin::mint(amount, &caps.btc_mint);
        coin::deposit(recipient, c);
    }

    /// Mint `FakeUSDT` to `recipient`. Caller must be `@resil`.
    public entry fun mint_fake_usdt(admin: &signer, recipient: address, amount: u64) acquires DummyCaps {
        assert!(signer::address_of(admin) == @resil, errors::not_authorized_publisher());
        assert!(amount > 0, errors::test_mint_amount_zero());
        let caps = borrow_global<DummyCaps>(@resil);
        let c = coin::mint(amount, &caps.usdt_mint);
        coin::deposit(recipient, c);
    }
}
