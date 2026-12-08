# Design decisions

The significant design decisions behind Predict — what was chosen, why, and the
main alternatives that were rejected. It complements the conceptual docs (which
explain *how* the protocol works) with the rationale for the shape it took. For
the invariants these decisions must preserve, see [invariants.md](./invariants.md).

> **Status:** pre-deploy, living record. The most recent decisions are at the end.

## Economic model

> **PARTIALLY RETIRED 2026-08-14 — leverage removed.** Retired: the first three bullets (deterministic floor, static per-order floor, pure knock-out liquidation) and "v1 scope exclusions". They describe the pre-removal floor/knock-out design; every position is now 1x, with no floor, no financed amount, and no liquidation. Kept for the decision record — see "Leverage removal" at the end of this document. **Still live:** D025 (mint-only ask band) and the adjusted-digital clamp decision, which is RP-15's design record.

- **Leverage is a deterministic floor, not a debt overlay.** A position is one
  binary (digital) contract whose live value is `range-probability value − a
  static floor`, floored at 0 (1× = zero floor); the floor is
  limited-recourse to its own order. *Rejected:* a borrow-index / normalized-debt
  overlay (leverage as a separable debt) and utilization-based borrow rates — the
  floor model keeps one contract with a static per-order floor, with no separate
  debt to track, price, or liquidate.
- **Static per-order floor.** The floor is snapshotted as `floor_shares` at mint
  and is independent of time, spot, and later admission-policy changes. Leveraged
  orders can use the same generic `(lower_tick, higher_tick]` range shape as 1x
  orders; liquidation remains mark-based against the order's current range value.
  *Rejected:* spot-dependent rates.
- **Pure knock-out liquidation.** A leveraged order is removed without paying the
  holder once it falls to/below `floor_amount / liquidation_ltv`; the holder's
  account position is the only remaining record, redeemed later for zero payout
  (the liquidated state is derived from the order's absence from the active
  index, not stored). *Rejected:* residual-paying liquidation; a stored
  tombstone table (removed as a duplicate of the account position).
- **D025 — The ask-price band applies to mint only — redeems price at the live mark.**
  The mint-time `[min_entry_probability, max_entry_probability]` band is admission policy: the protocol
  declines to become counterparty in the tail price regions where the curve is
  least reliable. Once a contract is live, redeeming at the live mark is the
  holder's right; a redeem clamp would systematically underpay legitimate
  deep-ITM winners near expiry (range probability legitimately approaches 1,
  consistent with settlement paying full quantity). *Rejected:* a symmetric
  redeem-side price band.
- **Adjusted one-sided digital prices clamp to probability bounds.** The
  pricing-safe envelope bounds `b`, `rho`, `m`, and `sigma` independently, `a`
  only through positive minimum total variance, and enforces no
  butterfly/no-arbitrage condition, so an admissible surface can push the raw
  skew-adjusted digital outside `[0, 1]` by an arbitrary margin at any
  moneyness. The one-sided UP price saturates to `[0, 1]` and range differencing
  floors at zero rather than aborting live mint, redeem, or liquidation reads;
  Block Scholes guarantees its published SVI surfaces are monotone and
  butterfly-arbitrage-free (response policy RP-15).
  NAV valuation additionally rejects an active-book surface whose finite
  boundary UP prices rise above the walk's running minimum by more than
  `pricing::price_monotonicity_tolerance`, headroom over the one-raw-unit
  fixed-point dust measured on real and healthy surfaces, because the aggregate
  payout-tree walk nets signed boundary contributions across orders; a rise
  within it is dust and prices through, charged on the quantity ending at that
  boundary so the mark never understates liability beyond boundary rounding.
- **v1 scope exclusions.** Double-sided range leverage, a fungible "2x beta" token,
  and utilization-based financing rates are excluded from v1 — exact strike-level
  liquidation indexing requires monotonic single-sided payoffs and history-independent
  floors, which those break.

## Data structures

> **PARTIALLY RETIRED 2026-08-14 — leverage removed.** The liquidation book is deleted; only the payout tree remains, and the packed order id no longer carries floor shares or serves as a sort key. Retired: the "Two sparse strike indexes" bullet below, and the floor/sort-key clauses of the order-id bullets. Kept for the decision record.

- **The order id is a packed `u256` — the single on-chain term store.** It packs
  the durable post-mint terms (quantity, floor shares, two strike ticks,
  sequence); there is no separate order table. It is self-authenticating,
  costs zero per-order storage, and doubles as the liquidation sort key.
  *Rejected:* unpacking to a sequence + `Table<u64, Order>`.
  > *2026-08-14:* the layout is now 132 dense bits — quantity lots, two strike
  > ticks, sequence. `floor_shares` is gone and there is no liquidation sort key.
  > The rest of the decision (packed id as the single term store) still holds.
- **Mint-admission policy is kept out of the order id.** Admission caps and price
  thresholds live in config, not in order decoding, so a future policy change can
  never retroactively invalidate an existing packed id. *Rejected:* also packing the
  entry price (`entry_probability` / `leverage_rank`) into the id — `floor_shares`
  reconstructs everything needed; revisit only if a flow needs the lossless entry
  price on-chain.
  > *2026-08-14:* the rejection still stands, but its reason no longer does —
  > `floor_shares` is gone, so nothing in the id reconstructs an entry price.
  > Admission policy stays out of the id because a policy change must never
  > retroactively invalidate an existing packed id.
- **`admin` is a dependency-leaf capability module.** *Rejected:* folding
  `admin`/`AdminCap` into `registry` — it creates a Move import cycle
  (`registry → protocol_config → admin`).

- **Two sparse strike indexes, both tick-keyed.** A sparse height-balanced (AVL)
  payout tree and a flat liquidation book coexist; the exact live NAV is read by
  decomposing the per-order liability across the two (`Σ qty·P` over the tree
  minus the leveraged floor-correction scan over the book).
  *Superseded:* balancing that tree as a treap keyed on `blake2b256(bcs(tick))`.
  Boundary ticks are caller-chosen, so a rotation key derived from a tick is a
  rotation key the caller picks: depth held only in expectation over priorities
  assumed random, and a caller could search for ticks whose priorities descend as
  the ticks ascend and force a spine. Rotations key on measured subtree height,
  which bounds depth for every admissible tick set rather than for a random one.
  *Superseded:* a dense paged NAV matrix (`{quantity, floor_shares}` with
  strike-weighted prefix sums), which existed only to make every LP supply/withdraw
  a cheap synchronous read. It and its whole mitigation stack (the valuation
  liquidation pass, the verified/unscanned bucket split, the uncertainty band, the
  Q-haircut conservative-NAV thread) were deleted when LP flows went async — the
  daily flush can afford an exact brute-force valuation, so the approximation and
  everything compensating for its error are gone.
- **A flat, paged, sorted-`u256` liquidation book**, binary-searched, with a
  bounded keeper head-scan plus a rotating passive watermark; only leveraged
  orders enter. Priority is encoded by storing the quantity field's complement, so
  an ascending id sort is largest-quantity-first with no decode. *Rejected:* a
  two-level skip-tree with slack certificates; a bucketed leverage book.
- **Liquidation priority is largest-quantity-first, not most-under-floor-first.**
  The sort key lives in the immutable packed id, and an order's health changes
  with the live forward/SVI state — it cannot be a static key. Largest-first is the best
  feasible static proxy for the quantity that matters (how much a stale order can
  overstate NAV). *Rejected:* most-under-floor-first (would require re-keying the
  book whenever marks move).

## Accounting and rounding

- **Per-expiry config is snapshotted immutable at creation**, so admin changes to
  the global template never reprice live orders.
- **The contract defaults ARE the genesis values (AUD-002).** There is no separate
  launch checklist; `config_constants` defaults (`backing_buffer_lambda` 0.31, caps,
  budgets) ship as-is unless an open item changes one. Configured values live in
  [configuration.md](./configuration.md).
- **Uniform round-down math** at 1e9 scale; solvency rests on bit-identical
  reserve↔payout pairing (a reserve and its payout derive from the same quantity
  via the *identical* helper). *Rejected:* mixed ceil/floor primitives, which
  introduced super-additivity drift and were deleted.
- **D026 — Strike-quantity math stays `u64`.** A `u128` widening was tried and reverted:
  the `u64` mul ceiling is accepted because the failure mode is a graceful per-tx
  mint abort at extreme strike×quantity (never a brick), and inline `u128` casts
  duplicated `fixed_math` semantics inside a core module. *Rejected:* the widening.
- **USDC pools with a pool-coordinated settled-market sweep.** The sweep returns
  LP cash to the pool, unregisters the expiry from active valuation, and
  materializes terminal profit — there is no expiry-only path that can strand
  capital. *Rejected:* a monolithic single-vault model; a separate expiry-only
  path. *Superseded:* the standalone `compact_storage` compaction step, deleted
  when the dense NAV matrix it reclaimed went away — the payout tree is
  full-lifecycle, so there is no dense per-market state to compact, and the sweep
  alone returns cash and deactivates the expiry.

## Backing and solvency (recent)

- **D030 — The live cash-backing reserve is a settlement floor plus a tunable liquidity
  buffer**: `max_net_payout + λ · (Σ net_payout − max_net_payout)`, with
  `λ` (`backing_buffer_lambda`) an admin template value, default 0.31. The floor
  — the maximum summed payout at any *single* settlement price — pays every
  settlement winner in full on every price path, because exactly one price
  settles a market and ranges that share no price can never all win together.
  The buffer sizes how much *early-exit* demand beyond the floor is funded:
  Monte Carlo and real-data simulation put 95th-percentile sequential-exit demand
  across studied disjoint books at 16–33% of the gap, so the default targets the
  upper end of that range while reserving ~31% of the old requirement on many-bucket
  books. A live redeem that would breach the reserve aborts and can retry
  smaller or later; closing a position releases λ of its own backing, so exit
  liquidity cannot be monopolized by one holder. `λ = 1` reproduces the summed
  reserve exactly. *Superseded:* the summed per-order reserve (full early-exit
  liveness at ~100% capital lockup — itself a cheap capital-lockup grief, since
  ~1 unit of premium locked N units of pool cash on N disjoint buckets); the
  original bufferless single-point reserve (documented full early-exit liveness
  it did not provide).
- **No pool funding-cap earmark.** Each market's own cash covers its reserve, so
  solvency is self-contained per expiry at the floor and the pool owes no
  standing backing to live markets. The snapshotted per-expiry allocation cap remains
  the per-flow funding ceiling, and the permissionless `rebalance_expiry_cash`
  (not the flush) tops live markets toward their reserve target. *Superseded:* the idle earmark
  (`idle ≥ Σ active (max_funding − net_funding)`), which pinned the full cap of
  pool capital per active market regardless of book shape and whose backing
  duty became void under the settlement-floor guarantee.
- **Keep the payout tree.** The tree's max-net-payout term is the enforced settlement
  floor that anchors the live reserve — an O(1) root read, and the structural
  proof that any reserve ≥ it always pays in full at settlement. The same tree now
  also serves the exact NAV linear walk (`Σ qty·P` over its live boundaries), so it
  is the single full-lifecycle live index. *Rejected:* folding settlement into the
  deleted NAV matrix and dropping the tree.
- **D032 — Inventory impact is the difference of one capped book-level potential.**
  Define the risk coordinate as the existing payout liability
  `L = M + λ(T-M)`, and charge mints / rebate voluntary live closes by the signed
  change of a convex potential whose marginal rate rises linearly to
  `inventory_impact_max_rate` at `B = max_expiry_allocation`, then remains capped.
  The rate snapshots at market creation, ships at zero, and cannot exceed 1.0.
  Charges sit in an isolated escrow excluded from NAV and every ordinary fee
  basis, and settlement releases the residual. One deterministic integer state function makes trade splitting and
  every closed cross-range cycle telescope exactly. The payout tree supplies
  O(log n) in-range/complement peaks needed to compute the true marginal move in
  `M`; the implementation evaluates the complete before/after liability so
  fixed-point buffer carries are part of the state difference. *Rejected:* a
  range-local skew multiplier tied to that range's current
  probability. Its entry and exit rates can be changed by trading another range,
  so a cycle that returns the book to its starting state can extract value. Also
  rejected: live cash/NAV as `B` (trader/pool flows could move the curve under
  existing positions), uncapped quadratic marginal rates, and treating charges
  as fee revenue available for pool sweep.

## Access and operations (recent)

- **Trading-loss-rebate claims have owner and keeper paths.** *RETIRED 2026-08-18 —
  the rebate was removed; see "Staking and the trading-loss rebate removal" below.*
  `claim_trading_loss_rebate` consumed owner auth and `claim_trading_loss_rebate_permissionless`
  Predict app-auth, so a keeper cron could resolve accounts after settlement without
  blocking owner claims when `PredictApp` was deauthorized. The last instance of that
  pattern, `redeem_settled` / `redeem_settled_permissionless`, is retired in package version 5.
- **The protocol reserve is write-only.** `protocol_reserve_balance` accrues
  protocol profit and exposes no admin withdrawal path. Decided (2026-07-21,
  predeploy RP-16): no withdraw entrypoint ships in this package — the reserve's
  eventual use (buy-and-burn, withdrawal, incentive recycling, solvency backstop)
  is deliberately undecided and the entrypoint lands with the package upgrade
  that decides it. The cut's booked-order timing property is accepted in the
  same entry. *Rejected:* an admin drain entrypoint in the launch package.
- **Account app-auth is intentionally full-account, package-level authority.** An
  app authorized through `account::AccountRegistry` can mutably load any
  `AccountWrapper` it is handed and use the normal `Account` balance/data APIs — so
  predict-user solvency depends on the account admin's app-authorization hygiene and
  every co-authorized app's honesty. *Rejected:* per-user/per-coin app scoping —
  don't add it unless a future account-margining design needs dependency-aware user
  app grants (e.g. blocking app revocation while open margin obligations require
  cross-app liquidation).

## Fees, staking, and rebates (recent)

> **RETIRED 2026-08-18 — DEEP staking and the trading-loss rebate were removed.** Every bullet in this section describes the stake-scaled loss rebate, its reserve, or the stake that gated it. None of that machinery exists: there is no `StakeConfig`, no rebate reserve, and no claim. Kept for the decision record — see "Staking and the trading-loss rebate removal" at the end of this document.

- **The staking programme ships at a zero benefit ratio, and each market freezes its whole
  benefit policy at creation.** `StakeConfig.max_benefit_ratio` scales the stake curve and
  defaults to `0`, so a market created from the shipped template pays no stake-scaled loss
  rebate. There is deliberately no boolean
  switch: "off" is just `0`, which also lets the programme run at partial strength on the way
  up. Every `ExpiryMarket` snapshots the whole config — ratio and both thresholds — at
  creation, and prices the rebate against its own copy; `set_template_max_benefit_ratio`
  and `set_template_benefit_powers` bind only markets created afterwards. *Why a scaled ratio
  and not tuned thresholds:* the `*_benefit_power` envelope has no setting that yields a zero
  benefit — the lowest admissible `lower_benefit_power` still pays a proportional rebate —
  so zero was otherwise unreachable for an admin. *Why snapshotted rather than read live:*
  the rebate resolves after the trade that earned it, at a post-settlement claim, so a
  retune would shrink or erase an already-earned rebate — measured at 2_500_000 -> 1_252_551
  for a full staker when the thresholds were widened post-trade, and the claim removes the
  account's expiry summary, so nothing could recover it. Freezing makes that unrepresentable
  rather than leaving it an operator-ordering hazard, and matches `StrikeExposureConfig`,
  which is already snapshotted per expiry for the same reason. The cost is accepted: raising
  the ratio likewise does not reach live markets, so the programme phases in over about one
  cadence period. Pinned by `settlement_flow_tests::
  retuning_the_stake_benefit_template_cannot_reprice_an_earned_rebate`. *Rejected (moot since
  the fee discount was removed — see "Stake fee-discount removal" below):* making
  `max_fee_discount` admin-tunable at zero, which would silence the fee side while leaving the
  uncapped rebate live, and would move an upgrade-required constant into tunable config.
  *Consequence:* while a market's ratio is zero, its rebate reserve still accrues at that
  market's `trading_loss_rebate_rate` and is released to the pool as the permissionless
  cleanout resolves each account after settlement, not at settlement itself (the settled sweep
  holds the reserve back). Zeroing that rate is likewise a template action, binding only
  markets created after the change.
- **Staking is a gaming-resistance gate for the loss rebate, not a reward per se.**
  The trading-loss rebate exists to move value from winners toward net losers; it
  must target *aggregate* net losers (per trader), else a balanced (50/50) book
  harvests it on its losing legs. Aggregation is sybil-gameable (one address per
  order), so the rebate is scaled by `benefit_ratio(active_stake)` — faking N loser
  accounts then costs N stakes. *Accepted limit:* stake is a refundable, plutocratic
  gate, porous to correlated/directional bundling; genuinely reaching unstaked retail
  would need off-chain identity (out of contract scope).
- **Stake benefit was applied twice, by design.** `benefit_ratio(active_stake)` scales
  both the mint-time fee discount (`× max_fee_discount`) and the settled loss rebate
  (`× trading_loss_rebate_rate`), which are independent config knobs sharing the one
  benefit curve. A high staker pays a small net fee — intended loyalty compounding, not
  a double-count bug. *Superseded 2026-08-18:* the fee discount was removed, so the curve
  now scales the loss rebate alone — see "Stake fee-discount removal" below.
- **Stake is account-global, not per-expiry.** One `active_stake` scales the rebate
  across all of an account's concurrent expiries; it is a rebate multiplier, not a
  per-market budget. It amortizes the sybil-gate cost across markets — accepted.
- **The rebate reserve is conservative by construction, and intrinsically so.** During
  a market's life the full `unresolved_trading_fees_paid × trading_loss_rebate_rate` is
  held out of NAV, because "did this trader net a loss" is unknowable until settlement,
  so the max payable must be reserved. This is the unavoidable cost of an aggregate-net-
  loss rebate; the residual (winners, unstaked, partial-benefit) returns to the pool as
  each account resolves. *Rejected:* removing the reserve (would require downgrading the
  rebate from a hard-guaranteed liability).
- **Unstaking before the cleanout forfeits a pending rebate.** The rebate reads
  `active_stake` at claim; an owner who unstakes post-settlement, pre-claim, is scaled
  to zero. Accepted (self-inflicted; the prompt incentivized sweep bounds the window).
- **`stake_deep` / `unstake_deep` carry no valuation-lock gate.** Staked DEEP is
  excluded from `pool_value`, so neither can move the flush mark; gating them would
  add lock contention for no solvency benefit.

## Oracle extraction (recent)

- **The oracle moved out of Predict into the standalone `propbook` package.** The
	  in-package `MarketOracle`, `PythSource`, `settlement_state`,
	  `market_oracle_config`, `market_oracle_writer_cap`, and `oracle_events` modules
	  were deleted. Live data now comes from Predict-unaware Propbook feeds:
	  `propbook::pyth_feed::PythFeed` (one global spot per Lazer feed), a source-level
	  `propbook::block_scholes_spot_feed::BlockScholesSpotFeed`, and source-level
	  `propbook::block_scholes_forward_feed::BlockScholesForwardFeed` /
	  `propbook::block_scholes_svi_feed::BlockScholesSVIFeed` objects with per-expiry
	  rows. Each is updated permissionlessly — the design intent is that a verified
	  update is self-authenticating, so there is no writer capability (the current
	  `block_scholes_oracle` payload is an unvalidated stub until the production
	  verifier lands; see risks.md).
  *Rationale:* the oracle suite is reusable by the wider ecosystem and has a clean,
  Predict-agnostic boundary; possessing a verified `Update` is the only proof
  needed. *Rejected:* keeping the bespoke in-package oracle with an `AdminCap`-minted
  writer cap. The math package `predict_math` was renamed `fixed_math` to match its
  now-shared, Predict-unaware role.
  *Superseded (in part):* the three Block Scholes feed objects and the stub-verifier
  caveat above were retired by the signed-store cutover — see "The Block Scholes
  feeds became signed-series stores gated by the production verifier" below. The
  extraction itself, the no-writer-capability intent, and the Propbook boundary stand.
- **Ownership split: the market owns flow state, `pricing` owns oracle ingress.**
  `ExpiryMarket` stores `propbook_underlying_id` and tick size, not the current
  oracle object IDs. `pricing` validates passed feeds against Propbook's current
  canonical binding and issues either an exact-history spot read for reference
  tick and settlement or a live `Pricer` after applying liveness, freshness, and the
  pricing-safe envelope. *Rationale:* Propbook owns source identity and canonical
  binding; Predict pricing owns the only conversion from Propbook objects into
  business logic.
- **Pyth-stale/unusable is a fallback, not an abort.** Live forward is
  `pyth_spot * (bs.forward / bs.spot)` when normalized Pyth spot is present and
  fresh, else the normalized Block Scholes `forward`. The BS spot and forward must
	  be fresh under the BS price window, and SVI must be fresh under its own looser
	  window (`EBlockScholesPriceStale` / `EBlockScholesSVIStale`; an absent or
	  non-normalizable BS input aborts `EBlockScholesPriceUnavailable` /
	  `EBlockScholesSVIUnavailable` instead).
	  *Rationale:* the BS forward feed alone carries a usable forward, so a momentarily
	  stale or non-positive/unrepresentable Pyth spot should not block trading. An oversized
	  normalized Pyth spot still aborts under Predict's pricing envelope. BS spot, forward,
	  and SVI are independent Propbook feeds, so price freshness and SVI freshness remain
	  separate policy windows.
	  *Now conditional:* both statements above describe the default only. "Switchable
	  live-forward source" below made the formula an admin setting, so with
	  `use_pyth_spot_for_forward` clear the Block Scholes forward is used on every load,
	  no fresh Pyth spot re-anchors it, and an oversized normalized Pyth spot is ignored
	  rather than aborting — `EPythSpotInvalid` guards only the value the re-anchor consumes.
	  *Now valuation-only:* the fallback still prices valuation, but while the setting is
	  on every live trade (mint, mint quote, and live redeem) refuses it, so a stale or
	  unusable Pyth spot now does block trading — see "Live trades refuse the Pyth-stale
	  fallback; valuation keeps it" under "Switchable live-forward source".
- **Predict does not version-gate the feeds.** The propbook feeds carry their own
  package version and a forward-only `migrate`; Predict reads them and never asserts
  their version. *Rationale:* an external, independently-upgraded package owns its
  own version policy; a stale feed caller is harmless (it just reads an old, still
  migratable feed). This removed the per-object `allowed_versions` mirror and
  `sync_*` entry that the old in-package oracle objects carried.
- **No inventory-aware mid shift.** *Rejected:* skewing the quoted mid by pool
  inventory — the aggregate drifts when the SVI surface moves and it carried an `i64`
  overflow risk (built, then fully reverted). Revisit only if the drift and overflow
  are solved AND skew is shown to help LPs.

- **The Block Scholes feeds became signed-series stores gated by the production verifier.** The three per-source feed objects and the stub `block_scholes_oracle` package were replaced by two per-underlying stores (`propbook::block_scholes_store`) keyed by the series id Block Scholes signs and written only through batch types the `bs_oracle` signature verifier mints. Holding a verified batch is the provenance proof, so relayers are untrusted. Each store pair is immutably bound to one provider base-asset spelling; typed spot, forward, and SVI ingestion derives the accepted ids through the provider-owned `bs_sid` package from the complete subscription descriptor, and forward/SVI expiry witnesses are checked through that derivation. Each observation carries its provider source timestamp and Sui execution time; the batch timestamp remains on the batch-ingested event for transport observability. *Rationale:* authenticity moves from the writer to the data, closing predeploy gate S-4. *Rejected:* keeping the stub constructors behind an allowlisted writer (retains our own key custody in the trust set), and an on-chain sid→slot mapping table (a registration step per new expiry on the market-roll path; deriving the provider-defined id from immutable store identity needs no state).
- **The SVI store's provider model became admin-set (DBU-906).** Block Scholes publishes more than one SVI surface per asset and expiry, each under its own model name, and the series id hashes that name. Each `BlockScholesSVIStore` now carries its model in a dynamic field set with the propbook `RegistryAdminCap` (`registry::set_block_scholes_svi_model`); an absent field reads as `"SVI"`, the model earlier versions hardcoded. Accepted and served SVI ids derive from the stored model, so the SVI id is no longer a function of immutable store identity alone; spot and forward ids still are. Setting the model requires the store at the running package version, so the previous package's writers, which derive under the hardcoded default, are retired before a second surface can be selected. *Rationale:* a network moves to the provider's SSVI-adjusted surface (`SVI_REGIME`) by an admin call while other networks stay on `"SVI"`, and rollback is the same call. *Rejected:* a hardcoded rename (moves every network at its next upgrade, before the provider settles the name), and a relayer-configured model (it could disagree with the store, and every SVI batch would then abort as a foreign series).
- **The SVI store's decimals became admin-set, and Predict prices SVI `a` and `b` at 1e18 (DBU-1152, P-33).** Block Scholes signs SVI at the decimals a relayer subscribes with, and the series id hashes them. At the default 9 an SSVI slice's `a` is a raw unit or two in the final seconds before a one-minute expiry, so input rounding moves prices by percent-scale amounts and a slice can fail the minimum-variance gate. Each `BlockScholesSVIStore` now carries decimals in a dynamic field, `9` or `18`, set with the Propbook `RegistryAdminCap` (`registry::set_block_scholes_svi_decimals`), and Predict reads them with every SVI row. At 18 it prices `a` and `b` at the 1e18 they arrive at and checks the minimum variance at 1e18 on both the stored tuple and the snapshot's rounded one, so every admitted snapshot can also price on its own before roll-down. A queued order's `VolSnapshot` cannot widen, so an admission at 18 records the full-precision tuple in a 64-entry SVI cache keyed by SVI source time (a source time seen with two different tuples is held by neither), a dynamic field `pricing` keeps on the market's UID, and the fill prices from it when the entry is the snapshot's whole calibration: `a` and `b` round to the snapshot's, and `rho`, `m`, and `sigma` equal them. *Rationale:* a network moves to the higher precision by an admin call once its relayer subscribes at 18, rollback is the same call, Propbook needs no storage-version bump because old-decimal rows are the same surface, and the change fits Predict's package budget once 57 internal function names are shortened. *Consequence:* Sui runs one Propbook version per transaction, so a Predict version from before the decimals, called alongside the new Propbook, reads 18-decimal rows and aborts on its input envelope rather than pricing them; a network switches to 18 only after its clients leave those versions. *Rejected:* a hardcoded 18 (moves every network at its next upgrade and needs a migrate), new receipt and queue-record types across Predict and the order-flow companion (full precision, but every queue path and both packages' layouts change), reusing spare receipt fields (fragile across stages, and a sell has none), and relaxing the 1e9 gate without 1e18 inputs (trades aborts for up to about twice the variance error).

## One canonical strike representation — absolute ticks (recent)

- **There is exactly one strike interpretation protocol-wide: an absolute integer
  tick from zero, `raw_strike = tick * tick_size`.** `strike_grid` (the market-local
  centered grid) was deleted and `strike_exposure/range_codec` is its replacement:
  it owns the tick→raw conversion at the pricing/settlement boundary and the
  settlement prefix threshold. Public entrypoints and events carry the
  `(lower_tick, higher_tick)` pair directly, and only the order ID packs the ticks.
  Order IDs, the payout tree, and the liquidation book
  all key on ticks; raw strikes are recovered only at the pricing/settlement
  boundary. *Rationale:* the centered origin existed only to page the deleted dense
  NAV matrix; once that was gone it just forced every order decode through
  `min_strike + index·tick_size`. Collapsing to one representation makes misaligned
  strikes unrepresentable and makes strike analytics feed-global. *Rejected:* keeping
  grid-relative boundary indices, storing raw `u64` strikes in the id (they do not
  fit), and an opaque id with a separate order table.
- **No-spot market creation.** Because the tick domain is absolute, market creation
  reads no live spot — it snapshots the cadence `tick_size` and starts with zero cash.
  `MarketCreated` carries `tick_size`, `max_expiry_allocation`, and
  `initial_expiry_cash` plus the immutable per-expiry policy snapshot, not min/max strike.
  *Rationale:* the only reason creation needed a fresh spot was to center the deleted grid; a market simply
  cannot admit risk until the normal live-pricing freshness gates pass. *Rejected:*
  re-adding a creation-time spot read purely to sanity-check the tick size against the
  asset's price scale — the tick size is sized operationally and a mismatch fails
  loud at the first mint.
- **Deep-tail pricing stays live, and it is computed rather than asserted.**
  `deepbook_predict_math::math::digital` takes log-moneyness as a difference of logarithms, `k = ln(strike) -
  ln(forward)`, so both tails price through the ordinary formula and converge on
  their limits via `d2`'s normal-CDF clamp. *Rationale:* the widened tick domain
  makes a deep tail reachable by a forward drift alone, and the NAV walk prices every
  live boundary — one unpriceable order would otherwise brick NAV, redeem, and
  liquidation for the whole market until settlement. The `[min_entry_probability,
  max_entry_probability]` admission band, not an abort, is what keeps the protocol
  from writing a tail it prices poorly. *Superseded:* the original form computed
  `strike/forward` as a fixed-point ratio and short-circuited to the exact digital
  limits when that quotient floored to zero or left `u64`. Those limits hold only
  while total variance is small, and the branch returned them without reading the
  surface, so a high-variance surface was mispriced by up to 100% in either
  direction — `predeploy/response-policies.md` RP-26. Removing the ratio removed the
  need for the shortcut. *Rejected:* a standalone reject-at-mint strike-range guard
  (redundant with the ask band on mint, and it would not cover redeem / NAV /
  liquidation, which re-price already-minted orders with no band); and bounding the
  SVI envelope so the shortcut became exact (no envelope that admits arbitrage-free
  surfaces can — RP-26).

## Async LP, exact NAV, and the privileged flush (recent)

- **LP supply/withdraw is asynchronous; the daily flush values the pool exactly.**
  LPs queue escrowed `request_supply`/`request_withdraw` (cancellable for an
  immediate refund, with request-time minimum-output limits), and a daily flush
  fills eligible queued heads at one frozen mark.
  *Rationale:* moving valuation off the trading hot path lets the flush afford an
  exact brute-force NAV, which deletes the entire approximate-NAV mitigation stack;
  the cost is a ~24h LP settlement delay. *Rejected:* an operator-posted NAV (this is
  a trustless on-chain crank) and a flush that pauses trading. A multi-tx crank was
  rejected here on the premise that it forfeits the single exact mark; the staged
  flush (below) overturned that rejection by freezing every market's pricer in one
  atomic snapshot and cancelling concurrent trades out of the valuation, which keeps
  the one exact mark the rejection existed to protect. Re-reading the oracle per
  valuation transaction stays rejected.
- **`current_nav` is the exact per-expiry mark — one mark, no band.** Per expiry,
  `current_nav = free_cash − marked_liab`, floored at zero, where the
  liability is the payout tree's boundary-linear walk alone, with no per-order
  correction (leverage was removed — see "Leverage removal" below). The flush
  prices supply *and* withdraw at the single `pool_nav = idle + Σ current_nav` (net of
  the pending-protocol-profit exclusion). *Rationale (audit L10):* one mark used in
  both directions must equal true recoverable value, so it must be exact — a
  conservative band would over-mint on one side or over-pay on the other. The
  supply-mark-≥-true directional invariant is satisfied with equality, up to
  fixed-point dust; RP-15's rise charge is its one recorded, bounded exception.
  *Superseded:* the optimistic supply mark + uncertainty-band withdraw fee of the
  approximate-NAV world.
- **The flush is privileged (cron-driven), not permissionless (audit L8).** Only a
  market-deployer `MarketLifecycleCap` (`start_pool_valuation`) may start a flush; the
  root-`AdminCap` flush path was removed (the flush is routine maintenance and should
  not ride the irrevocable root cap — admin keeps break-glass by minting itself a
  revocable lifecycle cap). The flush prices off the live oracle and Pyth updates are
  permissionless, so a flush-capable holder who manipulated the live oracle in a
  preceding tx could fill their own queued request at a mark they chose. *Rationale:*
  the cap-holder is trusted not to manipulate the oracle, and the cap is revocable
  (bounded blast radius, better key hygiene than the root cap). NAV manipulation is
  closed by privileging the start; dilution by the fair FIFO drain at the frozen mark.
  *Rejected:* a permissionless flush.
- **Cash maintenance is decoupled from the flush.** Cash rebalance and the
  settled-market sweep are standalone, permissionless, per-market entrypoints; the
  flush alone carries the exactly-once-per-market completeness proof (its snapshot
  stage's hot potato enforces only the one-transaction snapshot). *Rationale:* each
  maintenance op is per-market local and invariant-preserving, so it needs neither
  the completeness proof nor the valuation flag; keeping exits responsive
  (rebalance) must not wait for the daily flush. *Rejected:* a mode flag on one
  shared potato; two potatoes.

## Resumable lock-free flush (2026-08-24)

- **Valuation is resumable across transactions; the mark is frozen atomically and
  concurrent trades are cancelled out (RP-29 resolves C-1).** The flush's snapshot
  stage — one atomic PTB under a `SnapshotStage` hot potato — freezes every live
  market's `Pricer`, stamps those markets, and records each LP queue's eligibility
  cutoff; valuation then runs one market per transaction, reading each market's
  snapshot-instant NAV from state captured at the instant (see the in-tree
  snapshot decision below — originally a per-trade delta log replayed at
  valuation); `finish_flush` drains only pre-snapshot requests. *Rationale:* the joint object
  budget C-1 measured is gone by construction while trading never pauses — the
  original "flush that pauses trading" rejection above stands, and the exact-mark
  requirement (audit L10) survives because exactness is defined at the snapshot
  instant and reconstruction is exact. *Rejected:* a cross-transaction valuation
  lock over the whole mutation surface (pauses all trading for the window and turns
  a dead keeper into a protocol-wide pause); an approximate or banded mark (audit
  L10); per-market progressive locking (still pauses each market for the flush
  tail, at most of the review cost of corrections).
- **Duty inventory for the dropped whole-flush potato.** *Snapshot atomicity* —
  kept, type-enforced by `SnapshotStage`. *Completeness* — kept: sealing requires a
  frozen entry per expected market, finishing requires every expected market
  valued. *Authorization* — only the SNAPSHOT is privileged (a `MarketLifecycleCap`
  starts one); `value_expiry` and `finish_flush` are permissionless. (*Superseded
  for `finish_flush` 2026-10-08:* it now takes a flush operator, see "Delayed
  execution in three packages" below. `value_expiry` stays permissionless.) Completion
  is safe to open because the frozen mark and the per-queue drain budgets are both
  committed at the snapshot, so a stranger can neither reprice a fill nor grief by
  finishing with a zero budget (finish takes no budget), and `value_expiry` is
  idempotent so a stranger racing the keeper cannot wedge it. There is no abort or
  restart entrypoint: a stalled flush is superseded by a fresh `start_pool_valuation`
  (folding stop into start, discarding the in-flight valuation and re-snapshotting),
  and `finish_flush` refuses past `max_valuation_window_ms` for everyone including
  the operator, so recovery past the window is a fresh start. *Lock releases
  in-transaction* — surrendered for the valuation stage only, and what the flag
  now gates across transactions is fee-incentive sponsorship, config, and LP
  cancels — never trading, maintenance, or market creation (a new market sits
  outside the flush's frozen expected set and joins the next snapshot). *Vault binding* — unrepresentable (the
  valuation lives on the vault).
- **LP cancels are gated during a flush; new requests are not.** The frozen mark
  is on-chain readable once the snapshot lands, so an ungated cancel of an
  eligible request is a free option against a stale price; new requests are
  quarantined by the recorded queue cutoffs instead of a gate. *Rejected:* gating
  requests too (needless — the cutoff is airtight and keeps the queue live).
- **Cash maintenance runs mid-flush, compensated on every mark term.** *Superseded 2026-08-26 (vault-figure freeze) — the vault figures are now frozen at the seal, so nothing is recorded or reversed; see the entry at the end of this document. Kept for the decision record.* A
  pending market's snapshot cash is captured before any in-window move can touch
  it (originally recorded on the stamp and rolled back — see the in-tree
  snapshot decision below), and the move records on two flush accumulators that
  `finish_flush` reverses out of idle AND the profit basis's credits and debits,
  so the mark is invariant to maintenance timing. *Rationale:* gating the rebalance for the window left a
  market that exhausted its buffer mid-flush unable to admit mints or closes
  until the flush landed — exits paying for a purity gate — and a gross-only
  compensation would misprice the mark by the protocol profit share of every
  moved amount, so all three terms are corrected together. Settled sweeps stay
  uncompensated: a swept market contributes zero and idle is its recoverable
  cash's counted location. *Rejected:* gating `rebalance_expiry_cash` for the
  window (the exit-freeze above); compensating gross alone (mispriced by
  `share × moved`); a starter-gated maintenance entrypoint (needless — with the
  compensation the mark cannot be moved by rebalancing, so permissionless
  maintenance has no lever).
- **Settlement is never gated by a flush.** `try_settle` was gated per-market while
  the market carried an in-flight flush's stamp; that gate is removed. The frozen mark
  is settlement-invariant — `value_expiry`/`snapshot_nav` read only the stamp's frozen
  cash rows, the frozen pricer, and the payout tree's frozen shadow, none of which
  settlement mutates (`set_settled` sets scalars, the settled sweep moves live
  cash and deactivates, a settled redeem decrements a scalar — none touch the stamp or
  the tree shadow). So a market settles the instant it reaches expiry, even mid-flush
  and even before its own `value_expiry`, and the flush still folds its frozen
  pre-expiry mark. The snapshot stage still refuses to STAMP an already
  expired-unsettled market (`EExpiredMarketNotSettled`), now purely a "settle first"
  requirement — always satisfiable whenever an exact settlement source exists. RP-4's
  both-sources-absent case is UNCHANGED: if neither exact source yields a price the
  market cannot settle, the snapshot stage still refuses it, and starting the whole
  pool flush is still blocked. This meets RP-4's reopen condition only on the
  flush-gating side, not the oracle-availability side.

## In-tree snapshot capture (2026-08-26)

- **The snapshot state is captured in place, not journaled and replayed.**
  Supersedes the mechanism half of the 2026-08-24 entry (the staged lifecycle,
  cutoffs, and gating above all stand; the maintenance compensation was itself superseded 2026-08-26 — see the vault-figure freeze entry at the end). The stamp
  copies the two cash rows NAV reads eagerly at the snapshot instant; each
  payout-tree node copies its boundary quantities into a per-node shadow, keyed
  by the flush ordinal, immediately before its first mutation under that flush
  (copy-on-write — an untouched node is its own snapshot; prototyped in
  deepbookv3#1268). `snapshot_nav` is then the SAME linear walk as the live read
  over the captured terms, so rounding, clamping, and the monotonicity
  observation are identical by construction rather than by a reconstruction
  proof. *Rationale:* the replaced delta log carried three costs the capture
  does not — an equivalence obligation (replay must reproduce the snapshot walk
  bit-for-bit), a per-market trade budget (`max_valuation_log_ops`, whose full
  log froze that market's trading mid-window), and a per-trade recording hook on
  every mutation source that had to be enumerated (trades, then maintenance)
  rather than covered structurally. *Consequences that needed design rather than
  deletion:* a node emptied mid-window is retained as a live-zero husk so the
  frozen walk keeps its boundary — retention converts an existing node (never
  adds one, so the RP-30 cap is undisturbed) and every husk is removed by the
  next `value_expiry` to consume a snapshot on its market — its own flush's, or
  a later flush's for husks an aborted generation stranded — so retention is
  bounded by the market's next consumed valuation; the live walk skips husks (a husk
  is no live order's edge — the frozen walk that owns the tick still observes
  it); and the tree generation is the flush ordinal, so a stale snapshot from an
  aborted flush is superseded by activation and can never serve a frozen read
  (`EStaleValuationSnapshot`). *Rejected:* wall-clock snapshot keys (Sui's clock
  is commit-granular, and the flush ordinal already exists with the exact
  staleness semantics needed); purging husks on the trade path (walks the tree
  in a hot flow); counting retained husks outside the node cap (they are loaded
  by the valuation walk, which is the budget the cap exists to fit).

## Explicit exact-timestamp settlement (recent)

- **Settlement is one public permissionless transition.** `expiry_market::try_settle`
  consumes pricing's canonical exact-history selection and calls
  `StrikeExposure::set_settled`, which stores the terminal price and exact
  remaining payout liability together. The exposure's settlement-price option is
  the phase discriminator; settled redeem, pool rebalance, and valuation
  consume only that recorded phase. Keepers compose settlement first in the same PTB
  when needed. *Rationale:* one writer makes the market phase transition atomic,
  keeps price and book liability under one owner, and removes oracle ingress from
  every later settled consumer. *Rejected:* implicit settlement inside each consumer.
- **Pyth is exclusive for 30 seconds, then Block Scholes is an exact fallback.** Every settlement attempt reads exact Pyth first. At or after `expiry + 30_000`, Pyth absence permits the exact Block Scholes spot at the same timestamp; missing, zero, or over-wide fallback values return false. After the grace boundary the first successful transaction is final, so Block Scholes may win before a Pyth row that lands later; `MarketSettled` records the source. *Rationale:* the second independent exact source bounds the former Pyth-only permanent flush brick without admitting latest, nearest, interpolated, or administrative prices. *Rejected:* an admin settlement lever and approximate boundary lookup.
- **Expired-unsettled cash maintenance is a no-op.** A standalone rebalance after
  expiry moves no cash until `try_settle` succeeds; valuation still aborts through
  live-pricing expiry. *Rationale:* live cash targets have no purpose after expiry,
  while an unsettled market has no exact terminal liability from which to sweep.
- **Accepted consequence: exact-data liveness.** If both exact sources are missing
  after expiry, the market remains unsettled and live valuation aborts.
  *Rationale:* there is no solvency-safe NAV for a past-expiry-but-unsettled market —
  the single flush mark needs a true value that is settlement-dependent and undefined
  until the exact timestamp spot exists. Substituting contribute-0 dilutes incumbents
  on supply while free-cash over-pays withdrawals. *Rejected:* an approximate
  substitute mark for the unsettled market.

## Single version watermark on ProtocolConfig (recent)

- **One monotonic watermark replaces the per-object `allowed_versions` set + mirrors.**
  Versioning collapsed from `Registry.allowed_versions` (authoritative set) plus
  permissionlessly-synced `ExpiryMarket`/`PoolVault` mirrors to a single
  `ProtocolConfig.version_watermark`. A gated flow asserts
  `current_version!() >= version_watermark`. `ProtocolConfig` is threaded into every
  gated public entrypoint and was already present in nearly all of them, so this
  removed N copies of one fact, the cross-module gate call, and the `sync_*` surface.
  *Rejected:* keeping the set-of-versions scheme (non-contiguous support was never
  used; only a floor is needed) and carrying the watermark on `Registry` (it is not
  present on the trade/pool hot paths, unlike `ProtocolConfig`).
- **The setter derives the floor from the running binary, never an input.**
  `bump_version_watermark` takes no target — it advances the watermark to the
  compiled-in `current_version!()`. *Rationale:* the floor can only ever move to a
  version a published binary embeds, so admin can never set it above the running
  package and brick it; retiring old versions requires executing the bump from the
  upgraded package. *Rejected:* `set_version_watermark(value)` — an arbitrary value
  above the current version is a pure footgun (recoverable only by upgrade).
- **Monotonic, so version-disable is one-way.** The watermark cannot be lowered; a
  disabled running version is recovered by upgrading, not by re-enabling. The
  PauseCap version-disable path was removed — reversible emergencies are covered by
  `trading_paused` / `mint_paused` and the protocol-wide freeze (below).
- **A reversible protocol-wide freeze gives the version-disable blast radius without
  an upgrade.** `frozen` on `ProtocolConfig`, checked inside `chk_version`, halts
  every version-gated flow (mint, redeem, settlement, valuation, LP flush/supply/
  withdraw) when set; force-on via `PauseCap` (`registry::freeze_protocol_pause_cap`),
  lifted only by `AdminCap` (`set_frozen`, deliberately ungated so a freeze is never
  unrecoverable-without-upgrade). It reuses the watermark's blast radius by folding
  into the one gate (zero new call sites) but is reversible, where a version-disable
  recovers only by upgrade; account-package custody withdrawals and builder-fee
  claims stay ungated, so already-credited custody balances and earned builder fees
  remain withdrawable while frozen (unredeemed positions and pending LP-queue escrow
  are frozen until admin lifts it). *Rejected:* freezing via
  `bump_version_watermark` (it cannot set the floor above the running version, so it
  cannot freeze the current version at all, and relaxing its advance assert reopens a
  downgrade through an old package); and a one-way upgrade-to-resume freeze (it
  reimposes the upgrade cost the freeze exists to remove). Recorded RP-18; disclosed
  in `docs/risks.md`.
- **Gate placement is uniform: line 1 of every public `&mut` entrypoint, nowhere
  else.** Internal `*_internal`/`*_inner` cores do not re-gate (the public caller
  owns it), and the watermark setter + kill switches + revocations are the documented
  ungated bypasses. *Rationale:* "is this gated?" becomes a one-line grep instead of
  a delegation trace. The admin `ProtocolConfig` setters and the registry creation
  entrypoints were brought under the gate; per-account custody and builder-code
  config stay ungated so user exits survive a freeze.
- **Three deliberate pause/valuation-gate exemptions.** `rebalance_expiry_cash`'s grow
  direction (`top_up_live`) is NOT trading-pause-gated — pause blocks risk
  creation at the mint gate, while top-up only backs existing exposure and keeps exits
  fundable (gating it could starve redeems mid-emergency). `plp::lock_capital` carries
  no valuation-lock gate — it is legal only at `total_supply == 0` (both LP request
  entrypoints abort `ENotBootstrapped` until supply > 0), so nothing the lock protects
  can exist when it runs. `expiry_market::set_reference_tick` carries no valuation-lock
  gate — the reference tick shapes mint admission only, and a mint it admits mid-flush is
  invisible to the captured snapshot like any other trade, so moving it cannot touch the
  frozen mark.

## Near-expiry leverage block (recent)

> **RETIRED 2026-08-14 — leverage removed.** There is no leverage to originate or block; every position is 1x regardless of time to expiry. Kept for the decision record.

- **Leverage origination stops entirely inside a window before expiry.** Within the
  expiry's snapshotted `no_leverage_window_ms` the mint-admission cap is exactly 1x,
  regardless of entry probability. Near expiry a contract's probability can move far
  in a single tick, which can carry a leveraged order past its knockout before
  liquidation can fire — the LP absorbs that gap, so leverage is riskiest exactly
  where it is least useful.
  *Rejected:* a linear taper of the cap down to 1x at expiry. The taper's case was
  that a hard cutoff concentrates max-leverage opens just before the boundary, but
  both designs gate origination only — a position opened before the window carries
  full leverage into expiry either way — so the taper does not actually remove that
  incentive, and it prices a range of near-expiry leverage the block simply declines
  to originate.
- **The block replaces the low-probability curve inside the window, rather than
  scaling it.** The cap is 1x flat, not `1 + (max - 1) * risk_curve * taper`, so the
  policy reads as one sentence and the window is the only thing to reason about near
  expiry.
- **Admin-tunable per template, snapshotted per expiry, `0` disables.** It is a
  contract term like `max_admission_leverage`: future markets pick up a new value,
  live markets keep the one they snapshotted, so an admin cannot retroactively
  change a live market's economics. `0` is a deliberate escape hatch, mirroring how
  `expiry_fee_max_multiplier = 1x` disables the fee ramp.
- **Origination only; no repricing and no forced deleveraging.** Admitted orders keep
  their frozen floor `F` and their terms, and closing / liquidation / settlement are
  untouched. Reducing risk on positions already open into the window would need a
  different lever (e.g. a near-expiry `liquidation_ltv` tightening), not an admission
  gate.
- **This does NOT resolve O-1, and O-1 is not one of its arms.** O-1's exploit is a
  *1x buy-and-hold* of systematically underpriced contracts in `[0.60, 0.95)`
  (`evidence/o1-oracle-calibration.md`: +0.05 per contract at 0% fee, confirmed
  on-chain), and unleveraged minting stays open inside the window by design — so the
  mispricing edge itself is untouched. What the block removes is the leverage
  *amplifier* on that edge: across O-1's own price range the admission cap is
  ~2.8-3.0x, so leverage roughly tripled the exploit's return on capital and now does
  not. O-1's stated mitigations remain recalibrating the near-expiry surface or
  blocking the affected market shape outright; it stays OPEN, and near-expiry markets
  are still gated on it. Bounding the residual 1x exposure is a separate decision.

## Switchable live-forward source (recent)

- **The live-forward formula is an admin setting, not a hard-coded choice.**
  `PricingConfig.use_pyth_spot_for_forward` selects between carrying the Block
  Scholes basis on the fresh Pyth spot (`pyth_spot × bs.forward / bs.spot`, the
  default and the prior fixed behaviour) and using the Block Scholes forward
  directly. *Rationale:* off-chain calibration work reports the Block Scholes
  forward as the more accurate input (not yet recorded under
  `predeploy/evidence/` — treat it as a working result, not a measured one), but
  two facts block adopting it outright — settlement is Pyth-exclusive for 30 seconds and
  Pyth-preferred afterward but can finish from Block Scholes, so either live source can differ
  from the terminal source; and the Pyth spot's freshness advantage over the
  Block Scholes forward has never been measured against that accuracy gap. Colocation and other latency work can move that
  comparison, so the choice has to stay reversible from data rather than be
  frozen by a package upgrade. This does not supersede the Pyth-stale fallback
  decision above: with the setting off there is nothing to fall back from, and under
  the default the fallback still prices valuation, although live trades now refuse
  it (see "Live trades refuse the Pyth-stale fallback; valuation keeps it" below).
  It does narrow that entry's one sub-claim that an oversized normalized Pyth spot
  "still aborts under Predict's pricing envelope" — `EPythSpotInvalid` guards the
  value the re-anchor consumes, so with the setting off an oversized print is
  ignored along with every other Pyth print instead of aborting.
- **One global switch, live-read, valuation-locked.** It sits in `PricingConfig`
  with the freshness windows rather than in the per-expiry template snapshot, so
  it is not a contract term and it moves for every market at once — the same
  reasoning that makes the freshness thresholds live. The setter carries
  `chk_no_val`, so a single flush marks every market against
  one formula. *Rejected:* a per-market or per-expiry selector, which would let two
  live markets on the same underlying disagree about the forward and produce a
  mixed pool NAV for no calibration benefit.
- **D031 — No cross-source deviation guard comes with it.** Flipping the setting can move
  every live mark by the current Pyth-vs-Block-Scholes divergence. Nothing bounds
  that divergence directly: the envelope bounds each formula's inputs, and the
  re-anchored forward is deliberately not re-checked against it (its own bound is
  the basis factor, `forward <= 100 × pyth_spot`). Adding a band here would
  reintroduce exactly the state-triggered abort over an externally-controlled
  variable that response policy RP-5 removed. Disclosed in `docs/risks.md` instead.
- **Pricing keys on each Block Scholes update's provider source timestamp.** Spot and forward observations map the signed `value_timestamp` to `source_timestamp_ms`; SVI observations map the signed `svi_timestamp`. That one clock orders each series, gates freshness, is snapshotted onto the `Pricer` for trade events, and anchors the SVI `a`/`b` roll-down. A retransmitted batch with an unchanged update timestamp does not refresh or re-anchor the observation. The signed value/SVI batch timestamp is retained only in `BlockScholesBatchIngested` for transport observability. `model_timestamp_ms` is removed because it duplicated the update timestamp under an ambiguous local name. *Supersedes* the earlier publish-time policy. *Rationale:* Block Scholes confirmed that `value_timestamp` and `svi_timestamp` are the source times consumers should use; using the batch timestamp conflated transport with data age and let retransmission renew freshness without a new observation. *Rejected:* retaining separate `model_timestamp_ms` and `source_timestamp_ms` fields for the same observation clock, and keying freshness or roll-down on the batch timestamp.
- **Live trades refuse the Pyth-stale fallback; valuation keeps it.** While `use_pyth_spot_for_forward` is set, every mint, mint quote, and `redeem_live` aborts `pricing::EPythSpotUnavailable` or `pricing::EPythSpotStale` when the pricer it was handed fell back to the Block Scholes forward because the Pyth spot was missing, non-normalizable, or older than `pyth_spot_freshness_ms`. The check closes `expiry_market::assert_live_flow_allowed`, the gate every live trade shares. `load_live_pricer`, `current_nav`, `live_order_value`, and the flush snapshot still price on the fallback, and settlement and settled redemption read no live price. *Rationale:* the fallback exists so a gap in Pyth updates does not halt pricing, but it swaps the forward onto the lower-frequency source, and a live redeem moves pool cash at that mark just as a mint does. With the fallback open to either, a trade near the window edge could land on either side of the source switch, so exits are gated for the same reason as entries. Blocking an exit strands nothing: settlement prices from exact history rather than the live forward, and settled redemption stays open, so a Pyth gap delays an early close rather than trapping the position. Valuation is mandatory, so it keeps the fallback and the flush never stalls on a stale or missing Pyth spot. The check reuses the existing window instead of adding a separate threshold: the rule is "a live trade never executes on the fallback", it needs no new stored config, and it is the load's own selection predicate re-evaluated from the pricer's snapshotted Pyth timestamp, because `Pricer` cannot gain a field in a compatible upgrade. The cost of reusing the window is coupling: the bound on the Pyth age a trade executes against is also the point at which valuation switches source. *Consequence:* during a Pyth gap no live trade executes on any market of that underlying, early exits included, until an in-window update lands or an admin clears the setting or widens the window; the trading pause is unchanged and still blocks new risk only (RP-7). *Rejected:* gating mints only and leaving live redeems on the fallback, which keeps an exit able to execute on either side of the switch; aborting inside `load_live_pricer`, which would also stop valuation and stall the flush; applying the rule with the setting off, which would make a feed that prices nothing a liveness dependency for trading. *Revisit when:* a trade-only bound tighter than the fallback window is wanted (store it separately rather than narrowing the shared window), or Pyth gaps keep holders from closing early for long enough to warrant a separate exit policy. Earlier package versions lack the check, so it binds only once the version watermark retires them. RP-37 owns the response. *Retired with immediate trading (2026-10-08):* package version 4 makes the immediate mints and `redeem_live` abort before they price, and the re-bodied mint quotes carry no Pyth-freshness gate. A queued fill prices at the committed Pyth price for its τ, so the stored spot's freshness no longer reaches any trade.

## Leverage removal (2026-08-14)

- **Leverage, the static floor, and knock-out liquidation are removed entirely.** Every position is 1x: live value is `quantity × range_probability`, and a winning position settles for its full `quantity`. There is no floor, no financed amount, no liquidation book, no knock-out threshold, and no near-expiry leverage-admission window. *Rationale:* leverage's risk surface — the liquidation book, the NAV floor correction, the bounded liquidation sweep folded into mint and live redeem, the probability-sensitive admission cap, and the near-expiry block — was disproportionate to its value pre-launch; removing it collapses NAV to a single boundary-linear walk and deletes an entire class of keeper-timeliness risk. *Superseded:* every leverage/floor/knock-out decision above in "Economic model", "Data structures", and "Near-expiry leverage block", retired in place rather than deleted, per the response-policy register's RETIRED convention (RP-17).
- **Mint admission combines the entry-probability band, minimum premium, and maximum-payout bound.** `strike_exposure_config::assert_mint_admission` requires `entry_probability` inside `[min_entry_probability, max_entry_probability]` and `premium = entry_probability × quantity >= min_premium`; after the complete quote is assembled, `expiry_market::compute_mint_quote` requires `all_in_cost <= quantity`, so the trader's debit cannot exceed the position's maximum settlement payout. The probability band remains independent tail-pricing policy rather than being inferred from the variable fee. *Rejected:* keeping the admission machinery as a dead 1x-only code path — deleting it removes the liquidation book's guard surface entirely rather than leaving it unreachable; replacing the probability band with the maximum-payout bound — a low or subsidized fee would then admit tail prices the band deliberately declines.
- **NAV is the payout tree's boundary-linear walk alone.** `current_nav = free_cash − walk_linear(pricer)`, floored at zero. `walk_linear` still prices every boundary; what is gone is the `correction_value` term, the liquidation-book scan, and the price memo. The non-monotone-surface guard moved with the memo's deletion, from `pricing::ENonMonotonePriceMemo` to `strike_payout_tree::ENonMonotonePrice`, and is still evaluated at every boundary; since DBU-790 it aborts only on a rise past `pricing::price_monotonicity_tolerance` (RP-15).

See `predeploy/response-policies.md` RP-27 for the guard-duty inventory this removal required.

## Stake fee-discount removal (2026-08-18)

- **DEEP stake no longer discounts the trading fee.** `stake_config::fee_amount_after_discount` and the `constants::max_fee_discount` cap are deleted; mint and live redeem charge the fee `StrikeExposureConfig` computes, and neither path reads `active_stake` any more. *Rationale:* the discount was the half of the staking programme that had to be priced into every trade — it made the trading fee account-dependent, so the quote surface had to expose an account-aware variant whose answer went stale on an epoch boundary, and it forced the redeem path to clamp the fee before discounting so a discounted staker could not net exactly zero. Both benefits shipped at `max_benefit_ratio = 0`, so removing the fee side costs no live behavior and leaves one benefit to reason about. *Rejected:* keeping the discount at a zero cap — an unreachable multiplier through the hottest path in the protocol is still surface a reader and an auditor must clear.
- **`benefit_ratio` survives, scaling the settled loss rebate alone.** `StakeConfig`, its two-segment curve, the per-market snapshot, and the template setters are unchanged; only the fee consumer is gone. Stake, the epoch rollover, and the rebate claim behave exactly as before. *Consequence:* a fee quote is now the same for every account holding the same builder-code state, and `quote_mint_for_account` differs from the anonymous quote only by the builder fee. *Superseded 2026-08-18:* staking and the rebate were then removed entirely — see "Staking and the trading-loss rebate removal" below.
- **The fee-side pinning tests were dropped, not migrated.** `quote_mint_tests` lost the two tests whose subject was the discount (the mint-side snapshot freeze and the stale-quote/rolled-quote pair); the market-snapshot freeze remains pinned on the rebate side by `settlement_flow_tests::retuning_the_stake_benefit_template_cannot_reprice_an_earned_rebate`, and `stake_config_tests` now exercises the curve through `rebate_amount`. *Superseded 2026-08-18:* both surviving pins were deleted with the rebate itself — see "Staking and the trading-loss rebate removal" below.

RP-11's late-stake reasoning changed with this removal — the rebate is now the whole of staking's value rather than half of it, so the epoch activation gate is the only bound left on the late-stake leak. The register entry carries the updated reasoning and reopen condition.

## Staking and the trading-loss rebate removal (2026-08-18)

- **DEEP staking and the trading-loss rebate are removed entirely.** `stake_deep` / `unstake_deep`, the pool's `staked_deep` custody, the account's active/inactive stake split and its lazy epoch roll, `StakeConfig` and its two template setters, the rebate reserve and its `trading_loss_rebate_rate` (with the whole `ExpiryCashConfig` it was the only field of), both rebate-claim entrypoints, and the `DeepStaked` / `DeepUnstaked` / `TradingLossRebateClaimed` events are all deleted. *Rationale:* the rebate was the last surviving staking benefit after the fee discount went (see "Stake fee-discount removal"), and it is a mechanism the protocol ships disabled — `max_benefit_ratio` is `0`, so no market pays it. What it did cost, unconditionally, was solvency-critical surface: a second term in the expiry cash-backing invariant, a per-account per-expiry summary table with a claim as its only reaper, a permissionless claim flow whose economics needed their own gas measurements, and a one-shot claim whose ordering against settlement, unstaking, and the settled sweep had to be reasoned about. Removing it is the largest single reduction in tail-state surface available before the deploy freezes the ABI. *Rejected:* keeping the rebate without stake scaling — the stake was the sybil gate that made an aggregate-net-loss rebate targetable at all (a rebate paid at the flat rate to every address is farmable one address per order), so an unstaked rebate is a different and worse mechanism, not a smaller one.
- **The expiry cash-backing invariant is now payout liability plus the inventory-impact escrow.** `required_cash = payout_liability + inventory_impact_reserve`; `free_cash` nets out the escrow alone. The settled sweep therefore returns all free cash at settlement instead of holding a per-account reserve back until a keeper resolves it, and an expiry no longer strands cash waiting on a cleanout.
- **`ExpiryTradingSummary` is deleted with the rebate, not kept for its position count.** The summary's other three fields (fees paid, gross paid, gross received) existed only to price a rebate, and its open-position count only gated the claim. Its row was created lazily per account per expiry and removed by the claim, so keeping the table without the claim would leak one row per account per expiry forever. Position state is the `positions` table, which is complete on its own. *Consequence:* `expiry_position_count` and `trading_fees_paid` are gone from the public read surface.
- **`MarketCreated` no longer carries `trading_loss_rebate_rate`, `max_benefit_ratio`, or the two `*_benefit_power` thresholds.** The market policy snapshot keeps the strike-exposure terms only. Off-chain consumers of those four fields must be updated with this change.

`predeploy/response-policies.md` RP-11 is retired by this removal; the register carries the retirement note.

## Mint referral fee distribution (2026-08-21)

- **Referral rewards redistribute protocol proceeds without changing mint quotes.** A referred mint sends `referral_fee_rate × ((trading_fee − fee_incentive_subsidy) + penalty_fee)`, rounded down, to the referring Account. Builder fees remain an add-on owned by the builder, while inventory-impact charges remain isolated escrow; neither enters the referral basis. `MintQuote` remains the trader-payment decomposition because referral distribution does not change `all_in_cost`.
- **The referral rate is live protocol config.** `ProtocolConfig.referral_fee_rate` defaults to 10%, accepts 0% through 25%, and is read on every mint. Accounts and expiry markets do not snapshot it, so an admin update applies to subsequent mints protocol-wide.
- **Account stores identity and payment routing separately.** Referral creation snapshots the existing referrer's canonical Account ID for attribution and its outer wrapper receive address for `balance::send_funds`. The relation is immutable, direct, and one level. A newly created Account cannot refer to itself because its referrer must already exist and the registry permits one canonical Account per owner; common beneficial ownership across distinct owner addresses is not checked.
- **Mint events preserve attribution when payment is zero.** `OrderMinted` reports the calculated referral amount and the stored canonical referrer Account ID independently, so a zero rate or rounded-zero amount does not erase the referral relation from the event stream.

## Vault-figure freeze (2026-08-26)

- **The mark's vault-side figures are frozen at the seal, not corrected for afterward.** Supersedes "Cash maintenance runs mid-flush, compensated on every mark term" (2026-08-24). `seal_valuation_snapshot` captures idle, the profit-basis credits and debits, and the pending protocol cut into the `PoolValuation`, alongside each market's stamped cash and payout-tree shadows; `finish_flush` prices `pool_value` purely from those frozen inputs, and settled members are swept inside the snapshot stage so their recoverable cash is already inside the frozen idle. There is nothing to record and nothing to reverse — an in-window rebalance, surplus sweep, or settlement cannot reach the mark because every term it reads was captured at one instant (the atomic vault-wide freeze was prototyped in deepbookv3#1268). *Consequence:* the maintenance accumulators, their finish-time reversal arithmetic, and the standalone-settled-sweep deferral are all deleted; `value_expiry` moves no cash for any member, and the standalone settled sweep runs freely mid-window. *The one new gate:* `rebalance_expiry_cash` is refused inside the still-open snapshot stage (`ESnapshotStageOpen`), since a cross-move landing between a market's stamp and the seal's capture would split that cash across the two frozen figures — a single-transaction, starter-composable state, so the keeper's snapshot PTB never triggers it. *Rejected:* keeping the per-market maintenance-ordering record (the freeze removes the recording, so there is nothing left to order); collapsing the per-market stamped cash into one pool aggregate (that is pool-level netting — a silent LP-economics change; the per-market NAV floor is preserved).

## Storable mark separated from the trade pricer (2026-08-27)

- **`Pricer` stays non-`store`; the flush uses a separate `FrozenPricer`.** The staged flush needs one mark per market held across transactions, which first motivated adding `store` to the live `Pricer`. But non-`store` was load-bearing: it is the type-level guarantee that a `Pricer` cannot be persisted and replayed into a fund-moving trade (the trade paths gate a supplied `&Pricer` on market-id alone, with no use-time freshness check). Making the live type storable would have downgraded that guarantee to an unenforceable doc convention, opening a permissionless stale-mark replay against `redeem_live`/`mint_*` (RP-32). Instead `Pricer` keeps `copy, drop` only, and the flush carries a distinct `FrozenPricer` (`has store`) held only in `PoolValuation`, minted by `pricing::into_frozen` at the snapshot stage and thawed back to a transient `Pricer` by `snapshot_nav` — neither constructor nor unwrapper is public, and no trade entrypoint accepts a `FrozenPricer`. *Rejected:* `store` on `Pricer` guarded by the convention "every other path loads fresh" (a convention cannot bind an adversary's PTB); a runtime freshness re-check in every trade path (a per-trade cost and a new config knob, and it must be re-audited for every new trade entrypoint, where the type separation holds automatically).

## Pool-valuation authority split from the market-lifecycle cap (2026-09-03)

- **Starting the flush is its own capability.** `PoolValuationCap`
  (`capabilities/pool_valuation_cap`) is the sole authority to start the pool
  flush: `registry::generate_pool_valuation_proof` issues a transaction-local
  `PoolValuationProof` while the cap is allowlisted, and
  `plp::start_pool_valuation` consumes it. `MarketLifecycleCap` keeps market
  creation only. Both caps are minted by `AdminCap` into `Registry` allowlists
  (mint version-gated, revoke by ID ungated); admin keeps break-glass by minting
  itself a pool-valuation cap. *Rationale:* separation of duties by blast
  radius — a market-creation key can never choose the valuation instant, a flush
  key can never create a market, and each is revoked independently. *Rejected:*
  an allowlist on `PoolVault` with a direct assert in `plp` — it would have
  removed the proof indirection and dropped the registry from the flush
  transaction, but it splits capability allowlists across two homes; the
  registry stays the single home, and the proof bridges the `registry → plp`
  dependency direction exactly as it did for the lifecycle cap. *Supersedes:*
  the "sole flush authority" wording of "The flush is privileged (cron-driven),
  not permissionless (audit L8)" above and the *Authorization* line of the
  2026-08-24 duty inventory — both read `PoolValuationCap` where they say
  `MarketLifecycleCap`.

## Collateral named USDC on every network (2026-09-03)

- **The collateral type is `usdc::usdc::USDC` everywhere; its address is network-specific.** Testnet and localnet use `packages/usdc`; Mainnet replacements in the Predict and Sessions manifests consume Circle's pinned upstream source and its native-USDC publication records. The local test currency is never published to Mainnet, and its `Published.toml` never claims Circle's address. Dependency-source verification remains a separate deployment gate; a correctly resolved address does not prove bytecode equality. *Rejected:* generic collateral across all protocol signatures, a house stablecoin on Mainnet, and using the local test-currency implementation as Circle's source.
- **The testnet coin keeps the `DUSDC` symbol.** Only the type name has to match mainnet; the display symbol is what distinguishes the mintable test coin from native USDC in explorers and wallets, and it is metadata the `MetadataCap` holder can change without touching source.

## Pre-expiry no-trade window (2026-09-04)

- **Live quotes, mints, and live redeems abort inside `no_trade_window_ms` of expiry; the default is 2s and `0` disables it.** A binary's probability moves further per unit of spot as expiry nears, so a fixed oracle staleness is worth progressively more to whoever sees the move first — the edge scales as `sqrt(staleness / time_to_expiry)` and grows without bound as the remaining time goes to zero. No finite fee can price that region, and no achievable oracle cadence removes it: halving staleness only cuts the edge by ~29%. The window bounds the region instead of charging for it. The check lives in `assert_live_flow_allowed`, the one gate every live mint, quote, and live redeem already shares, so it cannot be missed by a new trade entrypoint that routes through it. *Consequence:* a holder cannot close in the final seconds and rides to settlement — safe rather than trapping, because settlement is permissionless and `redeem_settled` stays open. Settlement and settled redemption are deliberately unaffected, so the window delays a close rather than stranding the position. This does NOT resolve O-1: the window bounds where the adverse region is reachable, it does not calibrate pricing inside it, and the near-expiry fee ramp it leaves untouched ships disabled (`expiry_fee_max_multiplier` at `1x`). *Rejected:* pricing the region through the near-expiry fee ramp alone (the ramp is linear while the edge diverges, so it always undershoots the last moments, and covering the mid-region requires a multiplier that overtaxes ordinary trading by 3-4x); snapshotting the window per market at creation like the retired `no_leverage_window_ms` (a live global value can be widened on markets already trading, which is what an incident needs); blocking only mints (the same stale price is exploitable in both directions). *Changed 2026-10-08:* the immediate mints and `redeem_live` are retired and the mint quotes no longer check the window. It now bounds queued admission, which refuses a τ inside the window, and it is one term of the companion's cutoff.
- **The setter is not gated on `chk_no_val`, matching `set_trading_paused`.** The knobs that are so gated can be trapped by a stalled flush (RP-29's recovery path), and a safety control that cannot be widened during the incident it exists for is not a safety control. Nothing in the flush reads the window — it is consulted only on the live trade path — so mutating it mid-valuation cannot skew a frozen mark.

## No-shares USDC contributions to the pool (2026-09-22)

- **`plp::add_usdc_to_plp` joins USDC to idle and mints nothing, and the protocol takes no cut of it.** Incentives, operator top-ups, and any outside party paying the pool previously had no entrypoint. The adjacent paths each fall short for a different reason: `request_supply` mints shares against the deposit net of the supply fee, so only that fee reaches existing holders — zero as shipped, and even at the 5% ceiling a contributor would have to deposit 20x what they meant to give; `lock_capital` is one-time, admin-only, and mints 1:1; and `sponsor_fee_incentives` is excluded from NAV in both the pool reserve and each market's `fee_incentive_balance` (`current_nav` reads `market.cash`, which that balance is not part of), reaching pool value only as trades consume the subsidy into `market.cash`, capped at `fee_incentive_subsidy_rate` of each trade's fee and by the per-market live target and lifetime cap. The only pre-existing route for an arbitrary third party was losing trades on purpose, which needs a live mintable market and leaks the protocol's cut of the resulting terminal profit. The two shipped mechanisms that already move value to holders without minting shares are the supply and withdraw fee legs, both byproducts of LP activity rather than something an outside party can direct. The contribution joins `Ledger.idle_balance` — the same balance the flush drain reads — and leaves `total_supply` untouched, so the whole amount falls inside `gross_pool_value` under an unchanged share count and raises NAV per PLP for every current holder. It does not touch the profit basis: `profit_basis_debits`/`credits` track cash sent to and returned from expiries, so an outside contribution is neither, `pool_value` leaves `exclusion` unchanged, and the protocol reserve's default 10% share of profit takes none of it. *Consequence:* the contributed USDC is ordinary pool capital from the instant it lands — fundable into expiries, payable to withdrawals, and indistinguishable from fee income once in idle; the only record of who funded it is `UsdcAddedToPlp`. *Rejected:* crediting the contribution to `profit_basis_credits` so the protocol shares in it (an outside gift is not expiry P&L, and it would make the reserve's cut depend on donor generosity); an `idle_balance_after` field on the event (idle has no canonical post-state stream — `ExpiryCashRebalanced` moves idle without reporting it — so a second source would drift, per D035); reusing `min_supply_request` as the floor (it is a queue-admission policy that may diverge; `min_usdc_contribution` is its own knob at the same 10 USDC).
- **A contribution is refused when it would leave pool cash above 10 USDC per PLP (`EContributionExceedsPriceCeiling`).** This is the gate that makes the entrypoint safe to expose permissionlessly. RP-2 refunds every supply and withdraw head at a mark outside `[0.01, 100]` USDC/PLP, and `total_supply` grows only through a supply fill, so an above-ceiling pool can never price its way back down — the state is terminal. RP-2's risk profile rests on that state being unforceable ("attacker must win oracle-priced bets"); a contribution moves pool value up by an arbitrary amount with no bet to win, and against the 10 PLP genesis-lock share base about 1,000 USDC would have ended the pool's LP layer permanently, for anyone. The guard tests `ceil(cash/10) <= supply` (`constants::contribution_price_ceiling_factor`) on the pool cash the contribution is about to create: idle plus the net cash deployed into active expiries (`pool_accounting::deployed`). *Why a tenth of the band, not the band:* LP fills after a contribution only push the price up — shares round down, and retained supply and withdraw fees stay in the pool — so a pool contributed to exactly the band's 100 USDC/PLP leaves it on the next uneven or fee-charged fill; the first version did exactly that (found in the second external review). A tenth leaves LP activity nine times the pool's cash of room: rounding leaves under one PLP base unit's worth per fill, a supply fee at the 5% cap moves the price at most about 1.05x per flush, and retained withdraw fees cross only once they add up to that nine times. Deliberate supply-and-withdraw round trips can add them up; that route needs no contribution, predates this entrypoint, and costs the griefer the full amount (RP-2). Trading fees are the other one-way inflow the gate cannot see: with the ceiling at the band a single 50-contract mint carried a ceiling-parked pool out of it, while at a tenth it takes about ten times pool cash in fees. *Why pool cash and not pool NAV:* NAV needs a flush to compute, and pool cash is precisely the protocol-controlled share of it. It errs toward refusing: a market that lost cash to traders still counts what the pool sent it, so a contribution can be refused at or below parity until that market is settled and swept. Idle alone is not: the mark counts cash the pool moved into markets, and `rebalance_expiry_cash` is permissionless, so an idle-only test could be emptied into a market and passed again (found in the external review of #1315; the first version shipped with it). Parking stays neutral only while a market has returned no more than it was sent, because net funding floors at zero per market; RP-2 records that bounded gap; the guard's duty is to stop this entrypoint from *manufacturing* the degenerate ratio, which is the maintainable direction RP-2 already names, while market-driven NAV moves stay owned by RP-1/RP-2. *Why a one-sided test:* a contribution can only move the price up, so the band's floor is unreachable from here. *Why an abort is on-ladder:* this is a single-user, voluntary, user-recoverable action, not a shared or mandatory path — the contributor simply contributes less, or supplies real liquidity first and contributes after. *Consequence:* the admissible contribution scales with the share base (10x supply, minus current pool cash), which constrains seeding a nearly empty pool and is slack for a funded one. *Rejected:* leaving it to RP-2 at the fill site (RP-2 responds to a degenerate mark that already exists; it cannot un-brick one this entrypoint created); bounding a single contribution as a fraction of pool value (repeated contributions walk past any per-call fraction); gating the entrypoint behind `AdminCap` (it would make the path operator-only, which is the opposite of its purpose).
- **Requires a bootstrapped pool (`ENotBootstrapped`).** At `total_supply == 0` there is no share base to credit: the USDC would raise the value of the genesis lock's permanently non-withdrawable PLP and be unrecoverable by anyone. The same gate already guards `request_supply` and `request_withdraw`.
- **Refused for the whole flush (`chk_no_val`), not merely the open snapshot stage.** `rebalance_expiry_cash` is allowed mid-window because the seal froze idle alongside every market's stamped cash, so an in-window move genuinely cannot reach the mark. An external contribution is different: it is new value, not a move between two frozen figures, so landing before the seal pays that flush's queued withdrawals and landing after it does not — decided by nothing but when the contributor's transaction executed. Refusing it for the flush's whole life makes every contribution fully captured by the next snapshot, which is also why it needs no `ESnapshotStageOpen` check of its own. *Rejected:* the `chk_no_stage` gate `rebalance_expiry_cash` uses (it admits exactly the post-seal window whose payout ambiguity is the problem).

## Settled-redeem keeper allowlist (2026-09-25)

*Superseded (decided 2026-10-09):* package version 5 retires both settled redeems (see "The settled redeems are retired in version 5" under delayed execution), so from then on the allowlist gates nothing. These entries record why it existed.

- **`redeem_settled_permissionless` accepts only senders on an admin-managed allowlist, which ships empty.** Until now any sender could redeem any account's settled order without the owner's signature. The payout always went to the owner's account, but the caller chose when every account's positions closed and kept the storage rebate freed by deleting them. The entrypoint now aborts with `ENotSettledRedeemKeeper` unless `ctx.sender()` is in a `VecSet<address>` that `AdminCap` edits through `protocol_config::add_settled_redeem_keeper` / `remove_settled_redeem_keeper`. The name stays because a `public` function cannot be renamed or removed in an upgrade. *Rejected:* a new entrypoint that takes a keeper capability or a separate allowlist object, with the old one reduced to a permanent abort. It adds public surface, forces every keeper onto a new call target, and the upgrade policy still forbids adding a parameter to the existing function, so the sender is the only authority signal the deployed signature can check.
- **The set lives in a dynamic field on `ProtocolConfig`.** The entrypoint already takes `&ProtocolConfig`, and the struct's layout is frozen after deploy. The field is created on the first add, and an absent field reads as an empty set, so no migration transaction is needed. A `VecSet` fits a list of a few operator keepers: membership is a linear scan, and only `AdminCap` can grow it. *Rejected:* a new `ProtocolConfig` field (layout change, not upgrade-compatible); one dynamic field per address (constant-time lookup, but the set could no longer be read back as one value).
- **Granting is version-gated; revoking is not.** This follows the registry's cap allowlists: `add_settled_redeem_keeper` runs `chk_version` like every other grant, while `remove_settled_redeem_keeper` bypasses it, so admin can drop a compromised keeper during an emergency freeze.
- **The owner path never consults the allowlist.** `redeem_settled` with owner auth stays open to every owner, so an empty allowlist, a removed keeper, or a deauthorized `PredictApp` delays a settled close but cannot strand the payout. *Consequence:* a settled order nobody redeems stays open. Its payout backing stays in the expiry market's cash, which the settled-market sweep already keeps back, so the pool's free cash is unaffected; the cost is the position's storage until the owner or a listed keeper redeems it.
- **The allowlist binds only once older packages are retired.** Every earlier package version still carries the open entrypoint, and each keeps passing `chk_version` until the watermark moves past it. `current_version` becomes 4 with this change, and the gate takes effect only when admin calls `bump_version_watermark` from the upgraded package. That bump also retires every other older-version entrypoint, so integrators must be on the new package first.

## Admin-tunable fee-incentive subsidy rate and reserve withdrawal (2026-09-25)

- **The share of each mint's trading fee paid from sponsor-funded incentives is an admin setting read live at mint time.** It shipped as an upgrade-required 20%, which left no way to run a promotion at a different depth, or to stop spending sponsorship without a package upgrade. `protocol_config::set_fee_incentive_subsidy_rate` now sets it within `[0, 0.5]`, and every quote and mint reads `ProtocolConfig`'s current value, so a change reaches markets already trading, like `referral_fee_rate`. It is not a contract term: it changes who pays the trading fee (and, on a referred mint, shrinks the referral computed on the trader-paid part), not the fee charged or what a position pays out, so there is nothing to freeze per market. *Storage:* Predict is live on Mainnet, where adding a field to `ProtocolConfig` is not an upgrade-compatible change, so the rate lives in a dynamic field (`FeeIncentiveSubsidyRateKey`). An absent field reads `default_fee_incentive_subsidy_rate`, the fixed rate earlier versions charged, so the upgrade needs no migration call and behaves identically until the admin first sets it. *Consequence:* package versions before 4 compiled in the fixed 20% and never read the field, so until `bump_version_watermark` retires them anyone can mint through an older package at 20% — lowering the rate, including to zero, binds only after that bump. *Why the ceiling is one half:* at 100% a trader with a self-owned builder code could mint both sides of a market paying no trading fee, so volume and points metrics would be free to inflate against the sponsor's balance; at one half every mint pays at least half its fee. Any ceiling must also stay at or below one: above it the subsidy could exceed the fee and underflow the trader-paid fee, and at or below it the subsidy gains at most one unit per fee unit, which keeps the trader-paid fee nondecreasing in quantity and `mint_exact_cost`'s budget search exact (RP-36). *Why not valuation-gated:* the flush never reads the rate, and a subsidy consumed mid-flush lands in market cash after the snapshot captured it, matching the `set_referral_fee_rate` exception. *Rejected:* a per-market template snapshot (a promotion or a stop would not reach live markets, and each market would need its own dynamic field); a new struct field (breaks the Mainnet upgrade); a 100% ceiling (fee-free wash volume); raising the ceiling above one (breaks the bound above). *Version 6:* an underlying with its own fee schedule uses its own rate instead, read the same way (see [Per-underlying fee schedule](#per-underlying-fee-schedule-2026-12-07)).
- **The admin can withdraw the pool-level fee-incentive reserve, and only the reserve.** Sponsorship was previously irrevocable: anything a sponsor paid in stayed until it was spent on subsidies. `plp::withdraw_fee_incentives` lets `AdminCap` take any amount of `PoolVault.fee_incentive_reserve` as a `Coin<USDC>`. The reserve is excluded from PLP NAV, so a withdrawal takes nothing from LPs or holders; it is a trust assumption for sponsors, whose contributions are pooled and not earmarked, and `docs/risks.md` records it as the one admin withdrawal path on `PoolVault`. *Why not live markets' balances too:* each market holds at most the live target share in effect at its last top-up, and never more than its lifetime cap, that balance returns to the reserve when the market settles and is swept, and setting the rate to zero stops it being spent meanwhile. Recalling it would add a second admin path into every live market and a policy for crediting the per-expiry lifetime counters back. *Lifetime counters are not credited back* by the reserve withdrawal either: they bound what a market may ever receive, and a withdrawal does not change what any market already received. *Why not valuation-gated, in either stage of a flush:* no flush figure, frozen or live, reads the reserve. `sponsor_fee_incentives` keeps its existing gate; loosening it is out of scope here. *Wind-down:* a zero rate stops spending but not allocation — permissionless rebalances keep moving the reserve into new markets — so stopping incentives entirely is a zero rate plus a reserve withdrawal, or, once the watermark has retired versions before 4, a zero rate plus a zero live target (below). *Rejected:* refunding to the original sponsor (the reserve keeps no per-sponsor accounting, and adding it would mean new per-sponsor state); a withdraw-all variant (a PTB can pass `fee_incentive_reserve()` straight into the amount).

## Admin-tunable fee-incentive allocation rates (2026-09-25)

- **How much of the sponsor reserve each market may hold, and receive over its life, are admin settings.** Both were upgrade-required constants: each live rebalance topped a market's incentive balance up to 2% of its cadence `max_expiry_allocation`, and a market could receive at most 10% of it over its life. With the subsidy rate adjustable, those fixed slices decided whether the configured rate actually held: at Mainnet's 10,000 USDC allocation cap a market held 200 USDC, which covers only 1,000 USDC of fees at 20% (400 at the 50% ceiling), so a busy market lost its discount between rebalances while the reserve still held funds. The only admin lever that moved them was the allocation cap itself, which is also each market's pool risk budget. `protocol_config::set_fee_incentive_live_target_rate` and `set_template_fee_incentive_lifetime_cap_rate` now set them within `[0, 1]`, stored in dynamic fields on `ProtocolConfig` for the same upgrade-compatibility reason as the subsidy rate, with the old fixed shares as defaults so the upgrade changes nothing until an admin sets them. *The live target is read at every rebalance,* so a change reaches markets already trading; it never claws back a balance already allocated, so lowering it only stops further top-ups, and `0` stops allocation while leaving the reserve in the pool. *The lifetime cap stays a per-market snapshot* taken when the market is created (`RegisteredExpiry.fee_incentive_lifetime_cap` already stores it), so a change reaches only later markets; on Mainnet's 1- and 5-minute cadences that is within minutes, and it needs no new per-market state. *The two are independent:* a live target above a market's lifetime cap is allowed, because `note_alloc` already clamps every top-up to the market's remaining cap. A first version checked live target against lifetime cap in both setters; review dropped it, because it compared a live value with a template that reaches only future markets, gave no per-market guarantee (markets keep older caps), and blocked lowering the cap for new markets while keeping existing ones at a higher target. *Each market's cap is reported* in `FeeIncentiveLifetimeCapSnapshotted` at registration: with the rate admin-set, the cap can no longer be derived from `MarketCreated.max_expiry_allocation`, and `MarketCreated` cannot gain a field in a compatible upgrade. *Consequence:* package versions before 4 compiled in the fixed 2% and 10%, so until `bump_version_watermark` retires them, a permissionless rebalance through one tops a market up to 2% whatever the live target is, and a market created through one snapshots 10%. *Neither is valuation-gated:* the flush reads neither, and the reserve and the market balances they move between are outside PLP NAV. Both setters emit `FeeIncentiveAllocationRatesUpdated` with both post-state values. *The rate events stay separate:* `FeeIncentiveSubsidyRateUpdated` (what a mint spends) and `FeeIncentiveAllocationRatesUpdated` (how the reserve reaches markets) are different families; neither is on Mainnet yet, so merging them was possible and was left out deliberately. *Rejected:* per-cadence settings (new per-cadence dynamic fields, and nothing yet needs the 1- and 5-minute cadences to differ); a live lifetime cap recomputed at every rebalance (leaves the stored snapshot as dead state for a difference measured in minutes on current cadences); moving the allocation cap to fund incentives (it is the market's risk budget).

## Delayed execution in three packages (2026-10-08)

The decision identifiers below (DX-NN) name the delayed-execution decision records. [Delayed execution](../concepts/delayed-execution.md) describes the shipped behavior, and the response-policy register (RP-38 to RP-43) records the tail-state responses.

**The mechanism.**

- **Mints and early sells are queued and fill at Pyth's signed price for τ (DX-1).** τ is the last tick of the policy's Pyth Lazer channel at or before a short delay after placement, and nobody picks it or its price. The delay is an admin setting whose 800 ms compiled default is the launch setting (decided 2026-10-07), which puts τ 600 to 800 ms after the order on the 200 ms channel. An immediate trade priced at the on-chain spot of its own transaction, which reaches the chain after the price moved on faster venues, so a trader could know the fill was stale before sending it. Settled redemption of positions from immediate mints stays immediate.
- **Placement needs no fresh on-chain Pyth spot (DX-4), and the volatility inputs are copied at placement.** The fill re-anchors the order's own Block Scholes snapshot on the committed τ price, so the on-chain spot at placement only feeds the dry run. *Consequence:* a Block Scholes recalibration between placement and τ does not reach the order.
- **Commit accepts exactly the update stamped τ, and the backup tick is an on/off switch.** A cohort without a usable τ price waits for its deadline refund, with no early refund, because commit is open and the contract cannot tell a missing tick from a withheld one (DX-10). When the buffer is above zero, a cohort also accepts the single update one tick of its own stored channel after τ, once the gap wait has passed. *Rejected after a design review (2026-10-08):* a window of acceptable ticks, which let a caller holding several choose the price, and which reached extra prices after a channel change.
- **Anyone may commit, resolve, refund, fund a market, settle, and clean up (DX-5, decided 2026-10-06).** There is no keeper capability. A race cannot change an order's price, and `rebalance_expiry_cash` funds to a level the contract sets (DX-8). *Consequence:* the fill keeper's key has no special power, and fills do not depend on that keeper alone.
- **Each cohort is priced and filled on its own (DX-24, decided 2026-10-07).** A cohort without a price, or an order the market cannot pay for, never holds back the orders behind it. *Superseded:* a strict queue, in which one missing tick or one unpayable order stalled the whole market until its deadline. *Accepted (decided 2026-10-08):* fill order across cohorts is not fixed when different callers fill, which changes only who reaches scarce cash first while the inventory-impact rate is 0.
- **A fill never aborts on a τ-dependent value (DX-12), and a cash-short order is refunded at once (decided 2026-10-08).** Every failure at the tick is a refund reason. An order the market cannot cover is refunded with reason 8 and its fee returned, at the first fill attempt. Fills pay from the market's own cash and never draw on the pool. *Superseded:* holding a cash-short order for funding, which stopped resolve for every order behind it.
- **A mint is checked against spare cash on its own (DX-6).** Admission compares a mint's worst-case cash need with the market's spare cash and counts no other waiting order, so orders built to miss cannot lock a market's cash. Sells skip the check (decided 2026-10-06), so a large holder is not turned away. The rebalance target covers every waiting order's need instead.
- **A hard deadline, a cutoff, and a stuck gate bound the wait (DX-9, DX-11).** At or past its deadline, τ plus the stall timeout, an order can only be refunded. The cutoff keeps every deadline at least 5 seconds before expiry, and Predict checks that margin on every admission. Launch runs the no-trade window at 10 seconds, above its 2-second compiled default, so new orders stop about 11 seconds before expiry. Placement stops while commits stall, or while two or more cohorts are left unpriced (decided 2026-10-08).
- **A filled order stays in the market as an Open record (DX-13, decided 2026-10-08).** A keeper fill cannot create an account position, and v4 adds no claim into the account. The holder sells the record with `enqueue_redeem_open`, priced beforehand by `quote_redeem_open`, or the settlement walk pays it in cash. An early sell moves the whole position into the sell's own record (DX-14). *Superseded (decided 2026-10-08):* a claim that moved an Open record into the account, and an early sell of account positions. Both were removed before publication, because no live account positions exist to sell and v4 needs no exit for them.
- **A flat order fee, kept only when the order itself failed (DX-17).** The fee is per order, not per contract. It is kept for a limits or admission refund and returned for every refund the trader did not cause. The fee subsidy is reserved at commit and capped by the placement dry run's fee (DX-18).
- **Settlement never waits on the queue (DX-19).** Predict's `try_settle` settles from the oracle alone, and the companion's `settle_step` drains unfinished orders and then pays Open records, one phase per call, in batches bounded at 450 drain refunds and 900 payout visits so each call fits Sui's per-transaction limit of dynamic-field loads. *Superseded:* a phased `try_settle` that refunded, settled, and paid inside Predict. It made settlement wait on queue code that no longer fits in Predict.
- **The freeze stops fills but not refunds (DX-20).** There is no freeze refund. Waiting orders refund at their deadlines, because Predict's `release` checks only the version floor.
- **The watermark is the cutover (DX-21).** Admission waits until the watermark reaches the v4 cutover, so no older package runs while an order waits. `redeem_settled` and `redeem_settled_permissionless` are unchanged in version 4 for positions immediate mints left in accounts (decided 2026-10-08), and version 5 retires them (decided 2026-10-09, below).
- **The policy is admin-tunable without an upgrade (DX-22).** Three setters write it, timing fields together so the relational order is checked on the final state. None is gated on an open valuation, so a stalled flush cannot trap them.
- **Only a flush operator finishes an LP flush (decided 2026-10-08).** `finish_flush` takes an address on an admin-managed allowlist on `ProtocolConfig`. Its fills move idle cash, and the keeper that funds markets for queued orders must be able to predict idle. *Supersedes:* the permissionless finish of the resumable flush above. The drain budgets remain committed at the snapshot.
- **Keeper calls create no objects (DX-15).** Commit, resolve, refund, and the settlement walk take `&TxContext`, and admission creates and pins every payout-tree node a fill will touch, so the trader pays all new storage. A market's queue is created once, by a separate permissionless call.

**The package split.**

- **The order flow lives in a companion package, and pure math in a library, because Sui caps a package at 102,400 bytes.** The limit counts module bytes, module names, the type-origin table, and the linkage table, and it has never been raised. The delayed-execution build as one package measured 139,004 bytes. Predict can only grow by compatible upgrade, so its original ID, shared objects, coin types, and published types stay, and new code had to leave it. Predict version 4 measures 98,380 bytes. *Rejected:* a fresh multi-package deploy that splits Predict itself, which changes every original ID and the PLP coin type and needs an LP migration.
- **Dependencies point one way: companion → Predict → library.** Predict never names a companion type, so there is no cycle, and a companion change never forces a Predict upgrade. *Consequence:* Predict cannot call the companion. Settlement, valuation, and funding read Predict's own ledger instead of the queue.
- **Predict keeps every value-moving decision.** Each order-flow primitive is one complete Predict operation: it checks authority or a receipt, its own gates, and its bindings when it runs, makes the accounting decision, and moves the cash in the same call. Nothing proves state across calls. The companion keeps τ and deadline planning within Predict's bounds, the stuck gate, capacities, cohort order, the exact-or-backup tick choice, escrow custody, refund routing, and the events. Fills, fee routing, cash checks, `OrderMinted`, and `LiveOrderRedeemed` stay in Predict. *Rejected:* moving the tick-time quote helpers, the volatility snapshot, the cash-need computation, or fee routing to the companion, each of which would let a companion bug choose a price or a payment.
- **A witness-type allowlist, not a capability object.** `set_order_flow<W>` lists a witness type on `ProtocolConfig`. The companion's `OrderFlow` exists only inside companion code, so there is no bearer object to leak or rotate. Enabling is version-gated and disabling is not. Exits, `release` and `try_pay_settled`, need a receipt and no authority, so revoking the witness stops admissions and fills only.
- **One receipt with three stages.** `OrderReceipt` has `store` only, so it is consumed exactly once, and every primitive checks the stage it needs. A sell admission rewrites the open receipt it closes, so the sell cannot detach from its position, and every stage transition writes every field group, so nothing from one stage reaches the next. The six account fields are grouped into one `OrderParties` value because Sui's verifier caps a struct at 32 fields and the Move test VM does not enforce it. *Consequence:* the receipt layout is fixed at publish, and a later field needs a new receipt type.
- **Price provenance through the library (L).** Commit takes a `LazerPrice` that only `deepbook_predict_math` builds, and only from a Pyth-verified update, and Predict checks its feed, channel, τ or backup timestamp, generation time, and spot against the receipt. *Rejected:* a spot band around the order's Block Scholes spot, because near expiry a small spot error is a large probability error that a band admits. *Rejected:* decoding the Pyth update inside Predict, which costs about 1.4 to 1.9 KB and ties every Lazer format change to a Predict upgrade.
- **Escrow is held per record.** Each companion record holds its own escrow next to its receipt, so a refund pays exactly that record's escrow. `try_fill` and `release` take the whole escrow and apply one refund rule, so a refund keeps the order fee for reasons 1 and 2 whichever primitive runs it. *Consequence:* no shortfall or pooled residue can arise, and the `EscrowShortfall` and `QueueEscrowSwept` events of the single-package design are gone.
- **The desk is created at publish.** The companion's `init` creates and shares the one `OrderDesk` with the launch policy, and its `QueueRegistry`, so desk uniqueness holds by construction and both IDs come from the publish transaction. `init` has no clock, so it emits no policy event, and the launch policy is the desk's state at publish. The desk exists before the witness is allowlisted, and nothing trades until it is. *Superseded:* an admin call that created the desk once the witness was allowlisted, which left uniqueness to the admin. Each market's queue sits at an ID derived from the registry and the market, so a second queue for a market cannot exist.
- **Queue creation writes a registry, not the desk.** Every trading call reads the `OrderDesk`, so a permissionless call that wrote it would contend with all trading. Queue IDs derive from a separate `QueueRegistry` bound to the desk, which only queue creation writes and no trading call reads. *Superseded:* deriving queue IDs from the desk itself, which made each queue creation take the desk mutably.
- **`resolve` and `refund` visit at most 450 records per call, a bound on events only.** A fill emits two events, Predict's `OrderMinted` or `LiveOrderRedeemed` and the companion's `QueuedOrderFilled`, and a refund at most two, so one call emits at most 900 of the 1,024 events Sui allows a transaction even with both queues full. The cap does not bound the objects a call loads: each record, each distinct account's row, and each payout-tree node a fill or pruning refund walks is loaded, so a full call over distinct accounts and ranges can pass Sui's per-transaction object limit. Callers and keepers size `max_orders` from measured costs (DBU-892).
- **No USDC is ever sent to an address Sui would refuse.** Mainnet USDC is regulated, and Sui aborts any transaction that credits a denied address, or any address while USDC is globally paused. Every queue walker restarts at the same head record, so one such send would block a market's fills, refunds, and payouts for good. Predict and the companion read Sui's `DenyList` first: a fill for a denied receive address is refused with reason 9 and its fee returned, a denied builder or referral fee stays in market cash, a refund or change the address cannot take is parked in the record, and a denied winner's payout is skipped. Permissionless `claim_parked` and `pay_open` complete them once the address clears. *Rejected:* aborting, which would let one denied account stall a market, and sending the funds elsewhere, which would move a trader's money without them. *Accepted:* parked funds and skipped payouts wait as long as the address stays denied, and a global pause defers every refund and payout until it lifts.
- **The cutover is a fixed version.** Admission waits for the watermark to reach 4 (`constants::cutover_version!()`), not the running package's `current_version!()`. *Consequence:* a later Predict upgrade keeps placement open between its publish and its own floor bump.
- **Immediate trading is retired at any watermark.** `mint_exact_*` and `redeem_live` keep their signatures and abort `EDelayedExecutionRequired`. Trading is paused before the upgrade, so no window needs them. The mint quotes keep their signatures and are re-bodied on the queued fill's pricing at the clock, with `penalty_fee` 0, no trade-window or Pyth-freshness gate, and `EOrderFailsLimits` for a refused mint. The EWMA setters abort `EEwmaRetired`, since the congestion penalty no longer applies anywhere. Retiring them freed the instant pricing stack from Predict.
- **The settled redeems are retired in version 5 (decided 2026-10-09).** `redeem_settled` and `redeem_settled_permissionless` keep their signatures and abort `EDelayedExecutionRequired` at any watermark. A queued fill never enters the account, so from version 4 they can only pay positions immediate mints left in accounts, and Mainnet held none at the cutover: every position ever opened had closed, and trading had been paused since 2026-09-30. Version 4 shipped with both unchanged, and the retirement moved to the next upgrade (decided 2026-10-13). Until the watermark passes version 4, that package still runs both. The keeper allowlist stays on `ProtocolConfig` for upgrade compatibility and gates nothing. *Supersedes (decided 2026-10-08):* keeping both for positions immediate mints left in accounts. *Rejected:* a dedicated abort code. The retired immediate paths already share `EDelayedExecutionRequired`, so clients and alerts need no new code.
- **Predict's package and private function names are capped at 12 characters.** About 49 keep a longer name because they share an identifier with a public function or field, or with a dependency, where renaming would change the public surface or the call. Public functions, structs, fields, and events keep their names. *Consequence:* abort locations in transaction effects show the short names, and monitoring rules keyed on function names need updating.
- **Before any Predict watermark bump, relink the companion and Sessions.** A dependent runs the Predict version it linked at publish, so a skipped relink strands its queue at the bump: every call into Predict aborts, the drain included, until the relink is published. The library carries no version floor, and a library fix reaches Predict only through a Predict relink. The publish orders live in [architecture](./architecture.md#version-gating).

## Builder fee named per trade (2026-10-29)

- **A trade names the builder code it pays and a fee per contract, and an admin cap bounds every fee.** The fee was 10% of the trading fee capped at 0.5% of payout, the same for every builder, and was paid to whichever code the account had attached. Builders could not set their own fee, and the cap bound on almost every trade, so it was a flat 0.5c per contract in practice. Now the companion's `_with_builder` calls take a `BuilderCode` and a fee per contract, Predict's builder admission caps the fee at `builder_fee_cap` on `ProtocolConfig` (5c by default, at most the $1 payout), and the fill charges `quantity × fee` on mints and early sells. A fee above the cap is charged at the cap rather than refused, so lowering the cap never breaks an app's trades. Settlement payouts and refunds pay no builder fee. *Rejected:* a fee stored on the code and copied onto the account when the code is attached. An account is one per wallet and shared by every app its owner uses, so the last-attached app would be paid for trades other apps built, and a fee change would reach a user only when the code was attached again. Apps would end up re-attaching in every trade, which session-key trades cannot do.
- **The receipt records the capped fee, and the fill charges what it records.** `OrderReceipt` and `OrderParties` are frozen and cannot gain a field, but each stage leaves one unused: a mint never reads its sell floor `min_proceeds`, and a sell never reads the mint field `max_premium`. Builder admission caps the fee and writes it there, the open stage zeroes both, and `try_fill` charges the recorded fee to the recorded code. So Predict alone enforces the admitted fee, the companion stores nothing, and the keeper's fill loads no extra object per order. The fee is recorded per contract, not as an amount, because exact-amount and exact-cost orders learn their quantity only at the fill, and a cap change applies to the next order while waiting orders keep their recorded fee. *Rejected:* the companion keeping the fee in its queue and passing it to a new fill function. Only the allowlisted companion could pass a fee, and the trader's limits bound it, but the fill would have trusted the companion for a Predict invariant. Also rejected: a per-builder fee table on `ProtocolConfig`. Every trade reads `ProtocolConfig`, and anyone can create a code, so permissionless writes there would delay all trading under Sui's shared-object congestion control.
- **A sell's builder fee stops at what the sale returns.** It is capped at the redeem value left after the trading fee, as the earlier formula already was, so a sell never costs the trader money. A nearly worthless position can sell for nothing and still fill. Queued sells pay no congestion penalty, so a large sell fee cannot crowd out any other charge, even with a self-owned code.
- **Session keys may name only the builder the owner approved.** A session-key trade is built by the session holder, who could otherwise name its own code at the cap on every trade. `sessions::approve_session_builder` pins one code and a maximum fee per session in an owner-signed call, the session `_with_builder` wrappers refuse any other code or a higher fee, and `revoke_session` clears the approval. The pre-upgrade `revoke_session` stays callable and does not know about approvals, so `authorize_session` also clears any approval left on an address that is not currently authorized.
- **The companion admits every order through one admission with an optional builder.** `admit_mint_with_builder` and `admit_sell_with_builder` take an `Option<BuilderFee>`, and naming none admits exactly as the plain `admit_mint` and `admit_sell`, so the companion has one admission call per side instead of a branch per builder. The plain admissions stay public and working because a published function cannot be removed. *Consequence:* the builder-fee cutover gates only an admission that names a builder, so plain orders keep flowing through the upgraded companion before Predict's watermark moves.
- **Builder fees open only after the version cutovers.** Older package versions stay callable until their watermarks move and share the same queue and accounts. Predict version 4's fill, through the deployed companion's `resolve`, would charge the legacy fee from the receipt's builder code and ignore the recorded fee, and Sessions version 3's `revoke_session` and `authorize_session` together would keep a stale builder approval. So an admission that names a builder waits for Predict's watermark to reach `builder_fee_version` (5), while one that names none does not, and `approve_session_builder` waits for the Sessions watermark to reach 4. Both floors are fixed versions, like `cutover_version`, so a later upgrade does not close them again. *Consequence:* the rollout must move the Sessions watermark too, before apps can approve session builders.
- **A session approval caps the fee per contract, not the total.** An app that holds a session key and is its own approved builder can trade the account repeatedly and collect the fee on every trade. A per-session fee budget would bound that, but Sessions sees only placement, while the fee is charged at the fill on a quantity an exact-amount or exact-cost order learns only then, so the budget would have to move into Predict's fill. *Accepted:* the residual sits inside the trust a session grant already carries, since a session can place any trade for the account, and `docs/risks.md` records it.
- **Attribution follows the code the trade names.** `OrderMinted` and `LiveOrderRedeemed` now record `builder_code_id` whenever the order names a code, even at a zero fee, so a builder's share of volume includes apps that charge nothing. The plain admissions and quotes name no builder and charge none, and `set_builder_code` stays callable for compatibility but no longer affects fees. *Consequence:* the six codes attached to Mainnet accounts stop earning until their apps pass the code per trade, and an order queued before this upgrade fills with no builder fee.

## Admin-managed cadence table (2026-10-27)

- **Cadence lengths are an admin-extended table, not compiled constants.** The registry stores a `vector<u64>` of periods indexed by cadence ID as a dynamic field, created from the six built-in periods on the first `add_cadence`. Each underlying's terms keep their row shape, and rows written before a cadence was added read as disabled until the admin sets them. *Rationale:* a new market length (the first is 15 minutes) should take one admin transaction, not a package upgrade and a keeper release. *Rejected:* a seventh hardcoded cadence, which needs an upgrade for every later length; per-underlying period tables, since the slot rule needs one consistent set of lengths.
- **A longer period owns a shared expiry.** A cadence skips an expiry when another enabled cadence on the underlying has a longer period that divides it. For the six built-ins this is identical to the former rule that a higher ID wins, because their IDs are in period order. *Rejected:* keeping the ID order, under which an added 15-minute cadence (ID 6) would take every hourly, daily, weekly, and monthly expiry.
- **Periods are append-only and immutable.** A period is a whole number of minutes, at most one year, and unique; the table holds at most 16 cadences, which bounds the slot-rule scan in market creation. Changing a period in place would invalidate the watermarks and expiry grid of markets already created under it, so a length is retired by disabling it and replaced by adding the new one.
- **One underlying's enabled windows sum to at most the live-market cap.** Each enabled cadence keeps up to `window_size` markets live, and the pool refuses to register a live market past `max_live_expiry_markets`. The setter rejects a change that raises the sum past the cap; a sum already over it (set before the check existed) may shrink or stay, so an over-cap configuration can still be reduced or disabled. The check is per underlying because the registry's underlying table is not iterable, and it bounds steady-state creation only: markets an earlier, larger window or another cadence already created stay live until expiry. The market keeper never plans creations past the pool's remaining capacity, which covers both gaps. *Rejected:* reserving pool capacity per cadence, which would add accounting to every creation and expiry for a transient that the keeper already absorbs.
- **Rows grow past the six built-ins only for an added cadence.** Package versions from before the table read an underlying's rows with a fixed ID range and abort market creation once the rows are longer. A new underlying stores six rows, and writing built-in terms never extends them; setting an added cadence's terms, or creating its first market, does. *Consequence:* enabling an added cadence on an underlying stops that underlying's market creation through older package versions, so the market keeper must run the new version first. On Mainnet the watermark bump that ships with the table retires the older version.
- **Creation can name the expected expiry.** `create_and_share_expiry_market_at` aborts `EUnexpectedExpiry` unless the market manager selects the caller's planned expiry, so a keeper whose cached cadence table is stale fails instead of creating a market it did not plan or check against its creation blackouts. The original entrypoint stays for compatibility.

## Entry band narrowed at market creation (2026-11-05)

- **The lifecycle-cap holder can narrow a new market's entry band, never widen it.** The template band applies to every market, and only `AdminCap` can move it, so it cannot be tightened for the markets open across one window, such as a thin weekend afternoon, without tightening it for all of them. `create_and_share_expiry_market_with_band` narrows the new market's snapshot to the overlap of the template band and a requested band before the market is shared. Narrowing is a smaller power than the cap holder already has, since it can withhold a market entirely, and it can never admit a mint the template would refuse. *Rejected:* a cap-gated setter that narrows a market after creation. The market is shared inside the creation call, so the setter would need a second transaction, and the market would trade on the template band in between. It would also change a live market's terms, which the snapshot rule forbids.
- **A looser side keeps the template's value instead of aborting.** Each side takes the tighter of the request and the template, and the call aborts only when the two bands do not overlap. A keeper's band is configured off chain, so an admin who later narrows the template would otherwise stop every banded creation until the keeper's configuration changed. The overlap is the band both of them asked for. *Rejected:* rejecting any bound looser than the template, which turns an admin tightening into a market-creation outage.
- **A narrowed band applies exactly as the template's does.** Mint admission checks the range price and each finite leg against it, with no special case. *Consequence:* a range's price is its lower ABOVE probability plus its upper BELOW probability minus one, so a cap below `(1 + floor) / 2` admits no finite range. A 25c–50c band admits only one-sided contracts priced from 25c to 50c, and two-sided ranges need a cap of at least 62.5c. *Rejected:* a separate bound on the range price alone, which needs new per-market state and a second check at every fill, and Predict has no package room for either.
- **`MarketCreated` reports the market's own band.** Readers such as the SDK's quote preflight take a market's band from its creation event, so the event carries the narrowed band, not the template's.
- **One creation body serves all three entrypoints.** `create_and_share_expiry_market_with_band` takes an optional expected expiry and holds the creation body; `create_and_share_expiry_market` and `create_and_share_expiry_market_at` call it with the open band `[0, u64::MAX]`, so their behavior is unchanged. The expected expiry stays an `Option`, so a guarded call never skips the expiry check. *Rejected:* a zero sentinel for "no expected expiry", which would let `create_and_share_expiry_market_at(…, 0)` create the next market instead of aborting.

## Price-band fee multiplier (2026-11-05)

- **An admin can charge a multiple of the trading fee for contracts in chosen price ranges.** The fee curve depends only on the contract's probability through `sqrt(p(1-p))` and a floor, so the only way to price one part of the book differently was to change the whole curve or close the range with the entry band. `set_template_fee_bands` sets up to eight `[low, high)` bands with multipliers from 1x to 10x. *Rejected:* multipliers below 1x, so a misconfigured band can raise fees but never give them away.
- **The band reads the contract price, not the legs.** The legs are priced as above-strike probabilities, so a below contract at 55c has its one leg at 45c, and a range's legs are not its price at all. Keying on the range probability matches the price a trader sees and the premium or redeem value the trade moves.
- **Markets copy the table at creation, like the rest of the fee policy.** `StrikeExposureConfig` cannot gain a field, so the template is a dynamic field on `ProtocolConfig` and each market keeps its copy on its own UID. A change reaches markets created afterwards, which keeps a market's fee schedule fixed for the contracts written under it and lets every fee site, including the plain `quote_close` that takes no `ProtocolConfig`, read the band from the market alone. *Rejected:* reading the table live from `ProtocolConfig`, which would apply at once but would thread the config through every private pricing helper and leave `quote_close` reporting a different fee than the fill charges. *Consequence:* each market created while a table is set stores one more dynamic field, paid by its creator.
- **The multiplier applies inside the two queued pricing helpers, read once per order.** `mint_q_at` and `rdm_q_at` price every queued fill, admission dry run, and quote, so all of them charge the same banded fee; the sell fee is still capped at the redeem value after the multiplier. `price_mint` reads the band once from the range's price and passes the multiplier to every exact-cost budget probe, so no probe touches storage (RP-36); a close reads it once in `rdm_q_at`. The band depends on the price and not the quantity, so the fee stays nondecreasing in quantity and the budget search still probes what the fill charges. The test-only immediate paths keep the unbanded fee.
- **Predict sheds unreachable code and shortens internal names to make room.** On main, Predict was 81 bytes under Sui's 102,400-byte package limit with Mainnet's 13 linkage entries, and the bands cost about 1.1 KB. Four package functions and 21 error constants that only `#[test_only]` code reaches are now `#[test_only]` themselves, which leaves them in the test build only. With the keeper setters below and 42 shorter package and private function names, Predict ends 91 bytes under the limit on Mainnet. *Rejected:* moving the table check and lookup into `deepbook_predict_math`. Version 5's `predict_math` v2 is already published, so the Predict build would wait on another library upgrade. Also rejected: narrowing the feature to one band.
- **The settled-redeem keeper allowlist setters now abort.** The allowlist gated only `redeem_settled_permissionless`, which version 5 retires, so from version 5 it gates nothing. `add_settled_redeem_keeper` and `remove_settled_redeem_keeper` keep their signatures because a public function cannot be removed, but their bodies are a single `abort ESettledRedeemRetired`, and they no longer emit `SettledRedeemKeeperUpdated`. The key, the stored set, and the event type stay for upgrade compatibility. This frees about 250 bytes.
- **The bands ship in version 5, and the table is set only after its watermark batch.** A Predict version without the bands ignores them, and the order-flow companion and Sessions run the Predict version they linked. Version 5 already raises `current_version`, and its rollout relinks the companion and Sessions before moving the watermarks, which retires Predict 4. The admin sets a table only after that batch. Otherwise a companion still linked to Predict 4 fills banded markets at 1x while quotes from version 5 show the band. The setter does not check this, so it is an operations step.

## Per-underlying fee schedule (2026-12-07)

- **An admin can give one underlying its own fee schedule.** Every market took its fee terms and entry band from one template, so one asset could not trade on different fees from another, and a newly listed asset could not start on a narrower band, without changing every market. `protocol_config::set_underlying_fees` sets one underlying's base fee, minimum fee, expiry-fee ramp window and peak multiplier, fee-incentive subsidy rate, entry band and fee bands, and `remove_underlying_fees` drops them. An underlying without a schedule keeps the template and the global subsidy rate, so nothing changes until the admin sets one. *Stays global:* the referral rate, the builder fee cap, the incentive allocation rates and reserve, backing-buffer lambda, the inventory-impact rate, and the companion's order fee.
- **The schedule is set whole.** The setter takes every term and replaces any schedule the underlying had. Each term has its template setter's bounds, the entry band must have its minimum below its maximum, and an empty list of fee bands means no bands, not the template's. *Rationale:* a schedule that fell back to the template term by term would make each market's terms depend on two settings at once and would need storage per term. *Consequence:* while a schedule is set, the template setters and the global subsidy rate no longer reach that underlying. A zero global rate stops spending only on underlyings without a schedule, so winding incentives down also needs each schedule's rate set to zero or the schedule removed. *Rejected:* capping an underlying's rate at the global rate, which would keep a global zero binding everywhere but would also stop an underlying from running a higher rate than the default.
- **Fee terms, the entry band and the bands are copied at creation, and the subsidy rate is read live.** This keeps the existing split: the template's fee terms are contract terms fixed for each market, and the subsidy rate changes who pays the fee, not the fee (see [Admin-tunable fee-incentive subsidy rate](#admin-tunable-fee-incentive-subsidy-rate-and-reserve-withdrawal-2026-09-25)). Market creation snapshots the template with the schedule's fee terms and entry band written over it, and copies the schedule's bands or, without a schedule, the template's. The keeper's band narrowing then works inside the underlying's band. Commit and the mint quotes read `fee_incentive_subsidy_rate_for` with the market's underlying, which is public so SDK quotes can read the same rate. *Consequence:* a change to a schedule reaches markets created afterwards, while its rate reaches every market on the underlying at once.
- **The schedule is two dynamic fields per underlying on `ProtocolConfig`.** Neither `ProtocolConfig` nor `StrikeExposureConfig` can gain a field in a compatible upgrade. `UnderlyingFeesKey(u32)` holds the seven terms as a `vector<u64>`, and `UnderlyingFeeBandsKey(u32)` holds the bands. The second exists exactly when the first does. The vector layout is append-only: a later version may add a term at the end, and a reader of a later term must check the length. *Rejected:* a struct with named fields, which adds a type and its accessors to a package with about 200 bytes to spare.
- **Events report the copied values and the stored schedule.** `MarketCreated` reports the market's own fee terms and entry band, so readers that take them from the creation event see the underlying's values. It still does not carry the bands, so a market's bands are those of the last `UnderlyingFeesUpdated` for its underlying before the market's creation when that event set a schedule, and otherwise the table of the last `FeeBandsUpdated`. `UnderlyingFeesUpdated` carries the whole stored schedule after each set, and empty vectors after a removal. Removing a schedule that is not there changes nothing and emits nothing.
- **The setter opens at version watermark 6.** Package versions before 6 read only the template and the global rate, and the order-flow companion's permissionless commit runs the Predict version it linked. A schedule set while an older version could still run would apply on some paths and not others, since a market created through version 5 would take the template and a commit through it would reserve at the global rate. `set_underlying_fees` therefore aborts `EUnderlyingFeesCutoverNotReached` until the watermark reaches `underlying_fees_version!()`, which is fixed at 6. Removal is not gated, because no schedule can exist before then.
- **Version 6 shortens internal names to make room.** The schedule costs about 1.4 KB, more than the room Predict had left. Version 6 cuts 335 package and private functions, 322 distinct names, to six characters or fewer, including package functions that shared a name with a public function in another module, and Predict ends 202 bytes under the 102,400-byte limit with Mainnet's 13 linkage entries. *Rejected:* moving the schedule into `deepbook_predict_math`, which would make the Predict upgrade wait on another library publication.
