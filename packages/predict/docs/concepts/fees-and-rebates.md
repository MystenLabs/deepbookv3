# Fees and rebates

Every Predict trade — a mint or an early sell — carries a trading fee, and may also carry a builder fee. From package version 4 every trade is a queued order, which also pays a flat order fee, and the congestion surcharge of the retired immediate paths no longer applies. A referred mint redirects a configured share of the protocol-collected trading fee to the referring Account without increasing the trader's payment. A market may additionally run an isolated **inventory-impact charge/rebate**: risk-increasing mints pay into a dedicated escrow and voluntary risk-reducing live closes receive the matching decrease from it. The trading fee itself is shaped by an expiry ramp and, where the admin sets one, a price-band multiplier. This page describes each component, the reasoning behind it, and how they combine into the cash a trader pays or receives.

Every trader pays the same fee for the same contract. Predict has no fee tiers, no staking programme, and no loss rebate: the trading fee is a function of the contract and the market, never of who is trading it.

All fees are denominated in USDC (6 decimals), the settlement asset, and all ratios use Predict's 1e9 fixed-point scaling (`1_000_000_000` = 1.0 = 100%). For the actual configured rates and bounds, see [../design/configuration.md](../design/configuration.md); this page describes the mechanisms, not the numbers.

This page covers **per-trade** fees. The pool also charges an LP-side **exit** fee: PLP supply and withdraw are still priced at one exact pool-wide mark with no band or spread, and a flat rate is charged on top of that mark — on withdrawals only, as shipped. See [the LP fee](#the-lp-supplywithdraw-fee) below and [./liquidity-and-nav.md](./liquidity-and-nav.md).

## Where fees come from

Predict prices a range contract at its range probability `p` — the model's estimate that the settlement price lands inside the order's strike range (see [pricing-and-oracles.md](./pricing-and-oracles.md)). The trading fee is charged on top of that probability and is proportional to the order's `quantity`. A fee charged at mint is added to the all-in execution price, and a fee charged at an early sell is withheld from the payout. The fee is collected into the expiry's USDC cash custody (`ExpiryCash`), and the trader-paid portion is recorded in the trader's Predict account data.

The fee's terms live in `StrikeExposureConfig`, which each expiry snapshots at creation so that later admin changes do not reprice contracts already trading. The curve itself is evaluated by `leg_fee` in the [`deepbook_predict_math`](../../../predict_math/README.md) library. The composition, in the order the protocol applies it, is:

```text
leg_base_rate   = max( base_fee * sqrt(p_leg * (1 - p_leg)) , min_fee )
leg_ramped_rate = leg_base_rate * expiry_fee_multiplier(time_to_expiry)
leg_fee        = leg_ramped_rate * quantity
trading_fee    = band_multiplier(p) * sum(leg_fee for each finite boundary)

builder_fee     = quantity * min( named_fee_per_contract , builder_fee_cap )
referral_fee    = referral_fee_rate * (trading_fee - sponsor_subsidy)
```

The base trading fee and the expiry ramp together set the **fee rate** a trader pays. The builder fee is an **add-on** the trade names per contract, independent of the trading fee. The referral fee is not another charge: it is a distribution of protocol proceeds after the trader's total is fixed.

## 1. Base trading fee — a variance (Bernoulli) fee

Each finite boundary defines a Bernoulli leg with probability `p`. Its fee is proportional to `sqrt(p · (1 − p))`. A bounded range pays the sum of its two leg fees, each with its own minimum and rounding; above/below contracts pay one leg fee. Infinite boundaries contribute no fee, while finite strikes priced at zero or one still pay the minimum. The range probability continues to determine premium and live value.

```text
raw_fee_rate = base_fee * sqrt(p * (1 - p))
```

The fee is largest at `p = 0.5`, where the outcome is most uncertain and the contract carries the most two-sided risk, and shrinks toward the edges. At `p = 0` or `p = 1` the contract is certain and the variance term is zero, so the raw fee is zero. This ties the fee to how much risk the contract actually transfers to liquidity providers rather than to a flat percentage of notional.

Because the raw fee vanishes at the edges, a floor keeps near-certain contracts from trading effectively free:

```text
base_fee_rate = max( raw_fee_rate , min_fee )
```

As `p → 0` or `p → 1`, the base fee rate approaches `min_fee`; in the interior it rises with the variance term. `min_fee` is a per-unit rate, so a contract pays at least `min_fee · quantity` (the floor is applied before the expiry ramp, so inside the ramp window the effective minimum is higher).

Mint admission requires both the combined range probability and every finite leg's probability to lie in the market's `[min_entry_probability, max_entry_probability]` band. The lower leg uses ABOVE probability; the upper leg uses BELOW probability. Infinite boundaries are exempt. Minimum premium and the maximum-payout cost limit apply to the actual range purchase. These entry bounds do not restrict live closes: the summed leg fee is capped at the range's redemption value.

After every fee component and inventory-impact charge is assembled, mint admission requires `all_in_cost <= quantity`. Because `quantity` is the position's maximum settlement payout, a trader cannot mint a position whose total debit exceeds what the position can ever pay at settlement; the check uses the trader-paid fee after any sponsor subsidy.

## 2. Expiry fee ramp

As an expiry approaches, the remaining time for an LP to hedge or for a contract to revalue shrinks, while last-minute trades concentrate risk against the pool. The expiry ramp lifts the fee over a final window before expiry:

```text
phase      = (expiry_fee_window_ms - time_to_expiry) / expiry_fee_window_ms
multiplier = 1.0 + (expiry_fee_max_multiplier - 1.0) * phase
fee_rate   = base_fee_rate * multiplier
```

Outside the window (`time_to_expiry ≥ expiry_fee_window_ms`) the multiplier is exactly 1.0 and the ramp is inert. Inside the window the multiplier rises **linearly** from 1.0 toward `expiry_fee_max_multiplier` as expiry approaches. Setting `expiry_fee_max_multiplier` to 1.0 disables the ramp entirely. Both the window length and the peak multiplier are configured per expiry (snapshotted at creation).

The ramp applies identically to mints and early sells, since both create or unwind risk against the pool in the final window. A queued order's ramp is evaluated at its committed tick, not at the clock of the transaction that fills it.

### Price-band multiplier

An admin can make contracts in chosen price ranges pay a multiple of the trading fee, for example twice the fee for contracts priced from 50c to 60c. The bands are a table of `[low, high, multiplier]` entries over the contract price `p`, in 1e9 scaling:

```text
band_multiplier(p) = multiplier  if low <= p < high for some band
                   = 1.0         otherwise
trading_fee        = floor(band_multiplier(p) * sum(leg_fee))
```

The band reads the price of the contract being traded, the range probability that sets its premium or redeem value, not the probabilities of its legs. A below contract at 55c is in a 50c to 60c band even though its one finite leg is priced at 45c. The multiplier applies to the whole trading fee after the minimum fee and the expiry ramp, on mints and early sells alike, at the order's committed tick. It never lowers a fee: multipliers run from 1x to 10x, and a price outside every band pays 1x.

The table is a template on `ProtocolConfig` that each market copies when it is created, like the rest of the fee policy, so a change applies only to markets created afterwards. An underlying with its own fee schedule has its own table instead (see [Per-underlying fee schedules](#per-underlying-fee-schedules)). A table holds at most eight bands, sorted and not overlapping. Each band includes its low and excludes its high, so where two bands touch the shared price belongs to the upper one, and no band holds a contract priced at exactly $1. An empty table clears the template.

A larger trading fee raises everything computed from it: the referral share and the sponsor subsidy, which stays capped by the reserve the order's commit set aside. On a mint it counts toward the maximum-payout bound, so a large multiplier can make a mint on a very likely range refused, or make an exact-cost mint size down. On an early sell it is still capped at the redeem value.

### Per-underlying fee schedules

The base fee, minimum fee, expiry ramp, price bands, and entry band come from a template on `ProtocolConfig` that each market copies when it is created. From package version 6 an admin can give one underlying its own values for all of them, plus its own sponsor subsidy rate (`set_underlying_fees`). A market created on that underlying copies the underlying's values instead of the template's, markets already created keep theirs, and the subsidy rate applies at once to every mint on the underlying. An underlying without its own schedule uses the template and the global subsidy rate. While an underlying has its own schedule, changes to the template and to the global subsidy rate do not reach it.

## 3. Builder fee add-on

Front-ends and aggregators that route order flow to Predict earn a **builder fee** by naming their **builder code** and a fee per contract on each trade they build. The fee is a fraction of a contract's $1 payout in 1e9 scaling (5c is `50_000_000`), and the trader pays it on top of the trading fee:

```text
builder_fee = quantity * min( named_fee_per_contract , builder_fee_cap )
```

`builder_fee_cap` is one admin setting on `ProtocolConfig` that caps every builder fee. It ships at 5c and can be set anywhere from 0 to the whole $1 payout. A trade that names a higher fee is charged the cap rather than refused, so a lower cap never breaks an app's trades. Admission caps the fee once and records it in the order's receipt, and the fill charges that recorded fee, so a later cap change does not touch orders already waiting.

A trade names its builder through the `_with_builder` versions of the queued trade calls, which take the `BuilderCode` object and the fee. Anyone can create a builder code. A trader that names its own code pays the fee to itself. A trade that names no builder pays no builder fee. A code attached to the account with `set_builder_code` no longer affects fees: an account is shared by every app its owner uses, so a code attached once would pay one app for trades other apps built.

On an early sell the builder fee is charged per contract closed and stops at what the sale returns after the trading fee, so a sell never costs the trader more than it pays out. A sell of a nearly worthless position can therefore return nothing and still fill. Settlement payouts and refunded orders pay no builder fee: the fee is charged only when an order fills. On a mint the builder fee counts toward the maximum-payout bound (RP-33): a mint whose all-in cost, builder fee included, exceeds its quantity is refused, so a builder fee can cause an exact-quantity mint on a very likely range to be refused, or an exact-cost mint to size down.

Session-key trades name a builder only within what the account owner approved: `sessions::approve_session_builder` pins one code and a maximum fee per session, and the session's `_with_builder` calls refuse any other code or a higher fee.

Builder fees open only after the version cutovers. Older package versions stay callable until their watermarks move, and an older fill would charge the legacy fee from the order's builder code instead of the fee its receipt records. So an order that names a builder aborts `EBuilderFeeCutoverNotReached` until Predict's watermark reaches version 5, while an order that names none is admitted as before, and session builder approvals abort `EBuilderApprovalsNotEnabled` until the Sessions watermark reaches version 4.

The builder fee is split off the trader's payment and routed to the builder code's own object address using Sui's accumulator-based fund custody on the `BuilderCode` object — the USDC accumulates against the code object's address balance, and the code's owner can later claim all settled builder fees in a single call. The owner is fixed at creation and is the only address that can claim. For the object model and custody mechanism, see [../design/architecture.md](../design/architecture.md).

The builder fee never enters the pool's revenue — it belongs entirely to the builder.

## 4. Mint referral split

An Account created through `account::account_registry::new_with_referrer` immutably records the referring Account's canonical ID and wrapper receive address. On each mint, Predict reads the current protocol-wide `referral_fee_rate` and computes:

```text
referral_basis = trading_fee - sponsor_subsidy
referral_fee   = floor(referral_basis * referral_fee_rate)
```

Sponsor-funded subsidy is subtracted because it is not paid by the trader. Builder fees belong to the builder the trade names, and inventory-impact charges are isolated risk escrow, so neither enters the referral basis. Referrals apply only to mints. Early sells and settled redeems do not pay referral fees. Before package version 4 the basis also included the congestion surcharge.

The referral amount is split from the mint payment before the remaining protocol proceeds enter expiry cash. It therefore leaves `MintQuote.all_in_cost`, `max_cost`, and the trader's account debit unchanged. `MintQuote` describes what the trader pays, not how the protocol distributes those proceeds.

Predict sends the USDC to the stored referrer receive address with `balance::send_funds`. That address is the referrer's outer `AccountWrapper`, so the ordinary Account balance and `settle` flows make the funds claimable; the canonical referrer Account ID remains the attribution identity. `OrderMinted` records both the calculated `referral_fee` and the immutable `referrer_account_id`, retaining the ID when the configured rate is zero or integer rounding produces a zero payment.

The referral is direct and one level: Predict reads only the minting Account's stored referrer and never follows that referrer's own attribution. The referrer Account must exist before the referred Account is created, so a newly created Account cannot refer to itself; the registry does not otherwise infer or restrict common beneficial ownership across different owner addresses.

## 5. Congestion surcharge (gas-price EWMA, retired)

**Retired in package version 4.** Queued fills charge no congestion surcharge, and their `OrderMinted` and `LiveOrderRedeemed` report `penalty_fee` 0, as do the mint quotes. `set_ewma_params` and `set_ewma_enabled` abort `EEwmaRetired`. Each market still seeds its `EwmaState` at creation, because that layout is published. The rest of this section describes the mechanism as the immediate paths ran it before version 4.

Predict mirrors DeepBook core's gas-price penalty: trades placed during abnormal network congestion pay a surcharge. Each `ExpiryMarket` maintains an exponentially-weighted estimate (`EwmaState`) of the on-chain gas price — a smoothed mean and variance — folding the current transaction's gas price in on every trade:

```text
mean'     = alpha * gas + (1 - alpha) * mean
variance' = (1 - alpha) * variance + alpha * (gas - mean)^2
```

The estimate updates at most once per millisecond, and the squared deviation is taken against the pre-update mean. On the first observation (variance still zero) the variance is seeded directly from the squared deviation. The surcharge fires only when the current gas price is a high statistical outlier:

```text
z_score = (gas - mean) / sqrt(variance)
surcharge = penalty_rate * quantity   if  enabled and z_score > z_score_threshold,  else 0
```

The penalty is zero unless it is enabled, variance has accumulated, and the current gas price sits above the smoothed mean by more than `z_score_threshold` standard deviations. The surcharge is a flat per-unit add-on (`penalty_rate · quantity`), independent of the contract's probability. The penalty is **disabled by default**; `alpha`, `z_score_threshold`, and `penalty_rate` are admin-tunable and shared across markets, while each market evolves its own `EwmaState`.

Unlike core, the surcharge is computed against the **pre-trade** estimate: the trade is charged first, then its gas observation folds into the mean/variance (`predeploy/response-policies.md` RP-9). Judging each trade against the prior distribution is the standard anomaly-test order, and it makes the on-chain quote surface exact — `quote_mint`/`quote_mint_for_account` return the same penalty a same-state, same-gas-price mint charges.

One accepted weakness: because the first observation seeds the variance directly, a market's first post-creation trade made at an extreme gas price inflates the variance estimate and can suppress the surcharge for subsequent traders until the EWMA re-converges. The surcharge is congestion hygiene, not a solvency control, so poisoning it costs an attacker an extreme-gas transaction to save other people a fee.

The congestion surcharge is handled differently from the trading fee in the cash flow. It is withdrawn from the trader (at mint) or withheld from the payout (at redeem). On an unreferred mint or any redeem it rides into the expiry's cash as **surplus**; on a referred mint, the configured referral share is split from it first. It earns no builder cut. It compensates liquidity providers for transacting during congestion rather than being a fee on the contract itself.

## Inventory-impact charge and rebate

Inventory impact is an optional, path-independent transfer layered **on top of** the normal fee system. It is not trading-fee revenue, does not earn a builder cut, and is not a sponsor subsidy. `inventory_impact_max_rate` ships at `0`, so the mechanism is inert until an admin enables it for future markets. Each market freezes the configured rate and uses its cadence `max_expiry_allocation` as the immutable impact scale `B`; changing either template later cannot reprice its live book. The maximum valid rate is `1_000_000_000` (1.0, or 100%).

### Step 1: measure the book's payout liability

Let:

- `M` be the largest summed net payout at any one settlement price;
- `T` be the sum of every live order's payout (`quantity`);
- `lambda` be `backing_buffer_lambda`.

The existing live reserve liability is:

```text
L = M + lambda * (T - M)
```

A candidate range does not necessarily move `M` by its full net payout. The payout tree therefore reads the current maximum inside the range and in its complement in `O(log n)`, computes the exact prospective `M` and `T`, and evaluates the complete liability formula before and after the trade. Evaluating both complete states matters for integer arithmetic: rounding only the incremental buffer could miss a one-atom carry already accumulated in `lambda * (T-M)`. This charges overlapping exposure more than a cold disjoint range when it raises the book's worst settlement point.

### Step 2: map liability to one book-level potential

For maximum marginal rate `r_max` and scale `B`:

```text
phi(L) = r_max * L^2 / (2 * B)                  when L <= B
phi(L) = r_max * B / 2 + r_max * (L - B)        when L > B
```

Below `B`, the marginal rate rises linearly from zero to `r_max`: at 25% utilization the marginal rate is 25% of `r_max`; at 100% utilization it reaches `r_max`. Above `B`, it stays capped instead of growing without bound. On chain, `phi` is defined by one exact sequence of round-down fixed-point operations. Both directions evaluate that same integer function.

### Step 3: charge or rebate only the potential change

```text
mint charge       = phi(L_after)  - phi(L_before)
live-close rebate = phi(L_before) - phi(L_after)
```

This state-function construction is the key safety property. Splitting a trade, closing it in pieces, or cycling through ranges only creates intermediate terms that cancel. For any sequence that returns the book to the same state, total inventory charges equal total inventory rebates exactly, including integer rounding. A probability-local multiplier would not have this property: changing another range could change the price/rate used on exit and make a cross-range cycle profitable.

Mint charges remain inside `ExpiryCash` but are earmarked in `inventory_impact_reserve`. Required cash includes the earmark and free cash/NAV excludes it. A live close can spend only this reserve. Settlement releases whatever remains into ordinary expiry surplus, because no live close can occur afterward.

This design adapts established ideas rather than claiming a new optimal market-making model: convex cost functions price trades by differences of a global state function ([Abernethy, Chen, and Vaughan](https://arxiv.org/abs/1011.1941); [Othman et al.](https://www.cs.cmu.edu/~sandholm/www/liquidity-sensitive%20AMMs%20via%20homogeneous%20risk%20measures.wine11.pdf)), Synthetix integrates a linear skew curve so execution is path invariant ([SIP-279](https://sips.synthetix.io/sips/sip-279/)), and GMX computes price impact from the change between pre- and post-trade imbalance powers ([GMX fees](https://docs.gmx.io/docs/trading/fees/)). Predict's exact choice of `L`, the cap at `B`, and its integer rounding are protocol-specific adaptations, not results those sources prove optimal for range digitals.

## Sponsor-funded fee incentives

A sponsor can pay part of traders' mint fees. `plp::sponsor_fee_incentives` accepts USDC from anyone into a pool-level fee-incentive reserve that is excluded from PLP NAV, and `rebalance_expiry_cash` moves it into live markets. Each rebalance tops a market's incentive balance up to its live target, a share of the allocation cap the market took from its cadence (`fee_incentive_live_target_rate`, 2% by default), and a market can receive at most its lifetime cap over its whole life (`fee_incentive_lifetime_cap_rate`, 10% by default, fixed for each market when it is created and reported in `FeeIncentiveLifetimeCapSnapshotted`). Both are admin settings from 0% to 100% and are independent: a live target above a market's lifetime cap is allowed, and the cap still bounds what that market receives. A live target large enough to cover a market's fees between rebalances, with a lifetime cap that never binds, keeps the discount at the configured rate on every mint until the reserve itself runs out. Package versions before 4 compiled in the fixed 2% and 10% and ignore both settings: until the version watermark retires them, anyone can rebalance through one at 2%, and a market created through one gets a 10% cap. On each mint the market pays part of the trading fee from its own incentive balance:

```text
sponsor_subsidy = min( floor(trading_fee * fee_incentive_subsidy_rate) , market_incentive_balance )
trader_paid_fee = trading_fee - sponsor_subsidy
```

The trading fee charged never changes. The subsidy changes only who pays it. Early sells are never subsidized. A queued mint reserves its subsidy when its cohort is committed, at the rate in force then, and the fill uses at most that reservation (see [Queued orders](#queued-orders)). On a referred mint the referral basis above uses the trader-paid fee, so a higher rate also shrinks the referral share.

`fee_incentive_subsidy_rate` is an admin setting on `ProtocolConfig`, read at mint time rather than snapshotted, so a change applies to the next mint on every market, including markets already trading. An underlying with its own fee schedule uses its own rate, within the same bounds, and the global rate does not reach it (see [Per-underlying fee schedules](#per-underlying-fee-schedules)). It ships at 20% and can be set anywhere from 0% to 50%. At 0% nothing is spent on the underlyings that rate reaches, and allocated balances stay where they are. Stopping all incentive spending also takes each fee schedule's rate to 0, or removes the schedules. The 50% ceiling means a trader always pays at least half of every trading fee, so no promotion makes volume free: at 100%, a trader with a self-owned builder code could mint both sides of a market paying no trading fee and farm the sponsor's balance, making volume and points metrics free to inflate. Package versions before 4 charge a fixed 20% and ignore the setting, so it binds every mint only once the version watermark has retired them.

Sponsorship is not earmarked to its sponsor. The admin can withdraw any amount of the pool reserve with `plp::withdraw_fee_incentives`. The withdrawal reaches only the reserve: a live market's allocated balance returns to the reserve when the market settles and is swept, and can be withdrawn from there. Winding incentives down therefore takes two steps: a zero rate, globally and for every underlying with its own schedule, stops spending, and withdrawing the reserve stops rebalances allocating it into new markets. Once the watermark has retired versions before 4, a zero live target does the second step instead and leaves the reserve in the pool, where it can later be withdrawn or allocated again; until then a rebalance through an older version still tops markets up to 2%.

## How the components combine

The full flow for a single trade:

```mermaid
flowchart TD
    P[Range probability p] --> BF["Base fee: max(base_fee * sqrt(p(1-p)), min_fee)"]
    BF --> RAMP["x expiry ramp multiplier (>= 1)"]
    RAMP --> BAND["x price-band multiplier (>= 1)"]
    BAND --> FEE[trading fee = rate x quantity]
    NAMED[builder fee the trade names] --> BUILD["builder fee = quantity x min(named fee, builder_fee_cap)"]
    BUILD --> BUILDER[builder fee -> builder code address]
    FEE --> ROUTE[protocol fee routing]
    ROUTE --> COLLECT[net fee -> expiry cash]
    ORDERFEE[flat order fee per queued order] --> COLLECT
    ROUTE --> REF[referred mint: configured share]
    REF --> RACCOUNT[referrer Account receive address]
    L[Book payout liability L] --> PHI["inventory potential phi(L)"]
    PHI --> IMPACT["mint: charge delta / early sell: rebate delta"]
    IMPACT --> IRESERVE[isolated inventory-impact reserve]
```

Cash routing at trade time:

| Component | Charged on | Destination | Earns builder cut? |
|---|---|---|---|
| Trading fee | mint price / sell proceeds | expiry cash, net of any mint referral share (LP + protocol) | — |
| Builder fee | add-on per contract, named by the trade | builder code address | — |
| Order fee | escrowed at placement | expiry cash on a fill or a reason 1 or 2 refund, otherwise back to the trader | No |
| Referral share | protocol proceeds on referred mints | referrer Account receive address | No |
| Inventory impact | mint add-on / early-sell credit | isolated expiry escrow, and the residual becomes surplus at settlement | No |

A queued **mint** pays `premium + trading_fee - sponsor_subsidy + builder_fee + inventory_impact_charge` from its escrowed budget, and the unused budget returns to the trader. Referral distribution changes only where part of that payment goes. `max_cost` caps the all-in cost on every shape: `enqueue_exact_quantity` takes it with `max_probability`, which separately caps the per-contract probability at τ before fees, `enqueue_exact_amount` sizes to its `max_premium` and pays the fees and inventory-impact charge on top within `max_cost`, and `enqueue_exact_cost` sizes the fill so every component fits inside `max_cost`, taking the fee out of the spend rather than adding it. Every queued mint requires a finite `max_cost`. If the budget fill breaches its maximum payout, a conservative fallback may select a smaller fill and is not guaranteed to find the largest admissible one. A fill the market's cash cannot back is refunded rather than shrunk. A queued **early sell** pays the trader `gross_redeem_amount + inventory_impact_rebate - trading_fee - builder_fee`, with the builder fee capped at `gross_redeem_amount - trading_fee`, and `min_proceeds` floors that amount. The order fee is separate from both. At **settled redeem**, the winning payout is paid in full with no per-trade or inventory-impact rebate.

Before package version 4, the immediate `mint_exact_*` entrypoints withdrew the same sum plus the congestion surcharge, and `redeem_live` withheld it from the payout. The immediate exact-quantity mint accepted `std::u64::max_value!()` as an uncapped `max_cost`.

## Queued orders

A queued order pays the components above with four differences (see [delayed execution](./delayed-execution.md)).

- **A flat order fee.** Each queued mint or early sell escrows `order_fee` at placement, 0.02 USDC at launch. It is per order, not per contract. A fill moves it into market cash. A refund for the order's own limits (reason 1) or for admission (reason 2) also keeps it in market cash, and every other refund returns it.
- **Fees at the committed tick.** The trading fee, including the expiry ramp and the price band, is computed at the order's committed tick, so a late fill pays the same fee as a prompt one.
- **No congestion surcharge.** The fill's `OrderMinted` or `LiveOrderRedeemed` reports `penalty_fee` 0, and the referral basis is the trader-paid trading fee alone.
- **A reserved subsidy.** Commit reserves `min(subsidy_bound × fee_incentive_subsidy_rate, the market's incentive balance)` from the market's incentive balance, where `subsidy_bound` is the placement dry run's trading fee capped at the order's budget. The fill uses `min(trading_fee × rate, reservation)`, and the unused part returns to the incentive balance.

The referral rate is read when the order fills.

## The LP supply/withdraw fee

Everything above is charged on a *trade*. The pool charges one further fee on *LP exit*: a flat rate applied to the USDC leg of every executed fill, admin-tunable within a hard `0..5%` envelope.

The two legs carry **independent rates**, and they ship asymmetric:

| Leg | Config | Ships at |
| --- | --- | --- |
| Supply (entry) | `plp_supply_fee_rate` | **0** — entry is not taxed |
| Withdraw (exit) | `plp_withdraw_fee_rate` | **20 bps** |

An exit concentrates the pool's outstanding risk on whoever stays: the liabilities the pool has written do not shrink when an LP leaves, so the same risk is carried on a smaller base and risk per dollar rises for the remaining holders. NAV pays the exiting LP the mark, which is the expected value; it does not charge them for the variance they hand to everyone else. That is what the exit fee prices. A deposit moves risk the other way — it dilutes risk per dollar and is a benefit to the pool's health — so the supply leg ships at zero, and the knob exists only to keep that reversible without a package upgrade.

Each leg is charged on the USDC side at its own rate, frozen once per flush alongside the mark (never inside it):

- **Supply** — the fee, if one is ever set, is deducted from the escrowed USDC *before* shares are priced, so only the remainder buys PLP. The full escrow still joins pool idle; the fee is simply USDC that no new shares were issued against. At the shipped rate of zero a deposit mints its full pro-rata share.
- **Withdraw** — the fee is withheld from the marked payout, so the requester receives the net. The full escrowed PLP is burned either way.

Both legs leave the charge inside the pool, so it accrues to PLP holders pro-rata rather than to the protocol reserve.

That has a consequence worth stating for the leg that actually charges: a withdrawer who is *not* fully exiting is still a holder afterwards, so they recapture their own post-withdrawal share of what they just paid. A **full** exit pays the fee in full; a partial exit pays `F × (1 − post_withdrawal_share)`. The deviation from the nominal rate is largest for an exit that leaves the holder owning a large share of the pool, and vanishes as the exit approaches a full one. That is the right direction — the charge bites hardest on the exit that concentrates the most risk, and least on the LP who stays exposed — but it means the effective rate is not the nominal rate for every exit, which matters when calibrating it (`predeploy/open-items.md` P-27). The same identity would apply to a supply fee, which is one more reason entry ships at zero. Rounding is up, to the pool, consistent with the protocol's dust policy.

Two consequences worth stating plainly:

- **Request limits are net of the fee.** `min_plp_out` and `min_usdc_out` are compared against the post-fee result, so a limit means "what I actually receive", not the pre-fee quote. A caller sizing a limit should read the relevant leg's rate off `ProtocolConfig` and price accordingly.
- **Only executed fills are charged.** A request that is cancelled by its owner, refunded as non-executable at the mark, or still queued after a limit miss pays nothing.

The fee is deliberately separate from the mark. The mark stays the exact pool-wide NAV used in both directions; the fee is applied after it. This is what distinguishes it from the superseded uncertainty-band withdrawal fee of the approximate-NAV design, which distorted the mark itself.

## Related reading

- [pricing-and-oracles.md](./pricing-and-oracles.md) — how the range probability `p` that drives the base fee is formed.
- [liquidity-and-nav.md](./liquidity-and-nav.md) — the cash-backing invariant and how fee revenue reaches LPs.
- [../design/configuration.md](../design/configuration.md) — the configured fee rates, ramp window, and builder and congestion parameters.
- [../design/architecture.md](../design/architecture.md) — the `BuilderCode` object and accumulator-address fund custody.
