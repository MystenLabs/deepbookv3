// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

/// Stored oracle source-selection and freshness config for Predict quotes.
///
/// ProtocolConfig owns this mutable policy. Pricing reads it when resolving
/// live probabilities for mint and redeem flows.
module deepbook_predict::pricing_config;

use deepbook_predict::config_constants;

/// Source selection and freshness parameters used when resolving live Predict
/// probabilities.
public struct PricingConfig has store {
    /// Selects which live-forward formula pricing uses. True carries the Block
    /// Scholes basis on a fresh Pyth spot (`pyth_spot * bs_forward / bs_spot`);
    /// false uses the Block Scholes forward directly and no Pyth spot, fresh or
    /// not, moves a quote.
    use_pyth_spot_for_forward: bool,
    /// Fixed wall-clock maximum age for Pyth spot; it does not vary with time to expiry.
    /// Past it, while `use_pyth_spot_for_forward` is set, a live load falls back to the Block
    /// Scholes forward, which valuation prices on and every live trade (mint, mint quote, live
    /// redeem) refuses.
    pyth_spot_freshness_ms: u64,
    /// Fixed wall-clock maximum age for Block Scholes spot and forward; it does not vary with time to expiry.
    block_scholes_price_freshness_ms: u64,
    /// Fixed wall-clock maximum age for Block Scholes SVI parameters; it does not vary with time to expiry.
    block_scholes_svi_freshness_ms: u64,
}

// === Public-Package Functions ===

/// use_pyth_spot_for_forward
public(package) fun py_fwd(config: &PricingConfig): bool {
    config.use_pyth_spot_for_forward
}

/// pyth_spot_freshness_ms
public(package) fun py_age(config: &PricingConfig): u64 {
    config.pyth_spot_freshness_ms
}

public(package) fun bs_age(config: &PricingConfig): u64 {
    config.block_scholes_price_freshness_ms
}

/// block_scholes_svi_freshness_ms
public(package) fun sv_age(config: &PricingConfig): u64 {
    config.block_scholes_svi_freshness_ms
}

public(package) fun new(): PricingConfig {
    PricingConfig {
        use_pyth_spot_for_forward: config_constants::default_use_pyth_spot_for_forward!(),
        pyth_spot_freshness_ms: config_constants::default_pyth_spot_freshness_ms!(),
        block_scholes_price_freshness_ms: config_constants::default_block_scholes_price_freshness_ms!(),
        block_scholes_svi_freshness_ms: config_constants::default_block_scholes_svi_freshness_ms!(),
    }
}

/// set_use_pyth_spot_for_forward
public(package) fun st_upf(config: &mut PricingConfig, enabled: bool) {
    config.use_pyth_spot_for_forward = enabled;
}

/// set_pyth_spot_freshness_ms
public(package) fun st_psf(config: &mut PricingConfig, value: u64) {
    config_constants::ck_pya(value);
    config.pyth_spot_freshness_ms = value;
}

/// set_block_scholes_price_freshness_ms
public(package) fun st_bpf(config: &mut PricingConfig, value: u64) {
    config_constants::ck_bsa(value);
    config.block_scholes_price_freshness_ms = value;
}

/// set_block_scholes_svi_freshness_ms
public(package) fun st_bsf(config: &mut PricingConfig, value: u64) {
    config_constants::ck_svi(value);
    config.block_scholes_svi_freshness_ms = value;
}
