// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

// deepbook_margin's test helpers call `new_price_info_object_for_test`. A
// module extension only applies in the package being compiled, so each
// package that uses those helpers keeps its own copy, as margin_liquidation does.
#[test_only]
extend module pyth::price_info;

public fun new_price_info_object_for_test(
    price_info: PriceInfo,
    ctx: &mut TxContext,
): PriceInfoObject {
    PriceInfoObject {
        id: object::new(ctx),
        price_info,
    }
}
