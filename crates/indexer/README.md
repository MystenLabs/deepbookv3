# DeepBook indexer - WIP

The DeepBook Indexer uses sui-indexer-alt framework for indexing DeepBook move events. 
It processes checkpoints from the Sui blockchain and extracts event data for use in 
applications or analysis.

---

## Checkpoint decoder compatibility

The Core indexer must decode every transaction in a checkpoint before it can filter DeepBook events. The older Sui revision `3c0f387e` rejects `TransactionExpiration::Validity` (variant 3), which is present in public Testnet checkpoint 384489661. The workspace now locks the Sui dependency family to `25e8dad32548bef9386a084f45e5ef233817d81b`, whose SDK supports ML-DSA-65 signatures. The previous SDK rejected signature scheme `0x07` in checkpoint `411075747`, stalling all committed Testnet pipelines at `411075746`. The regression suite retains that checkpoint, checks all 11 transactions decode, and verifies a byte-for-byte BCS roundtrip.

`cargo test -p deepbook-indexer --test checkpoint_compatibility_tests --locked` decodes the public transaction `FR9z9yLfmHEJBKRvRqsd6qoK4Ty6fXYFMj5EH3e5Ukk` from checkpoint 384489661, checks its digest and allowed proposers, and verifies byte-for-byte BCS roundtrip.

Recovery requires rebuilding and redeploying the indexer, then resuming from its existing watermarks. Do not skip the failing checkpoint or advance watermarks manually. Confirm `order_update` and `order_fill` checkpoint timestamps catch up and compare recent on-chain orders with the Core API; a Ready pod alone does not establish ingestion health. The shared workspace dependency update also affects the server, so validate both crates before release.

## Testnet margin v17 events

The `ConditionalOrderPartiallyExecuted` event was introduced by Testnet margin v17 at checkpoint `400627255` (upgrade transaction `8XZho1pj6MFiBme81AKnfXAiWoreadksveDQoEaezbEt`, October 29, 2026). Its on-chain type origin is `0x0ad965f35189c7eca57d4718c8f5bf1b7f9f7eb4ced6d5b7aa6496a16d71e8d2`, so the indexer must recognize that address as well as older margin package addresses.

That checkpoint is an inclusive starting boundary for the `conditional_order_partially_executed` pipeline only. `--first-checkpoint` applies only when a pipeline has no persisted watermark; it cannot override an existing zero watermark. Recover existing progress through a coordinated operation, and do not use this boundary to bootstrap unrelated pipelines whose history starts earlier. Verify actual event rows as well as watermark advancement, because an unrecognized event address can otherwise be silently filtered out.

## Getting Started

### Prerequisites

Ensure that the following dependencies are installed:

- **Rust** (latest stable version recommended)
- **PostgreSQL** (version 13 or higher)

### Installation

Clone the repository:

```bash
git clone https://github.com/MystenLabs/deepbookv3.git
cd deepbookv3/crates/indexer
```

### Running the Indexer

To run the DeepBook Indexer, you need to specify the environment and which packages to index:

#### Basic Usage

```bash
DATABASE_URL="postgresql://user:pass@localhost/test_db" \
cargo run --package deepbook-indexer -- --env testnet --packages deepbook
```

#### Parameters

- `--env` (required) – Choose the SUI network environment:
  - `testnet` – For development and testing
  - `mainnet` – For production (note: margin trading not yet deployed on mainnet)

- `--packages` (required) – Specify which event types to index:
  - `deepbook` – Core DeepBook events (orders, trades, pools, governance)
  - `deepbook-margin` – Margin trading events (lending, borrowing, liquidations)
  - You can specify multiple packages: `--packages deepbook deepbook-margin`

- `--database-url` (optional) – PostgreSQL connection string. Can also be set via `DATABASE_URL` environment variable.

- `--metrics-address` (optional, default: `0.0.0.0:9184`) – Prometheus metrics endpoint address.

#### Examples

**Index only core DeepBook events on testnet:**
```bash
DATABASE_URL="postgresql://user:pass@localhost/test_db" \
cargo run --package deepbook-indexer -- --env testnet --packages deepbook
```

**Index both core and margin events on testnet:**
```bash
DATABASE_URL="postgresql://user:pass@localhost/test_db" \
cargo run --package deepbook-indexer -- --env testnet --packages deepbook deepbook-margin
```

**Index only core events on mainnet:**
```bash
DATABASE_URL="postgresql://user:pass@localhost/test_db" \
cargo run --package deepbook-indexer -- --env mainnet --packages deepbook
```

#### Important Notes

- **Margin events on mainnet**: The margin trading package is not yet deployed on mainnet, so `--packages deepbook-margin` will fail on mainnet.
- **Database migrations**: The indexer automatically runs database migrations on startup.
- **Environment variable**: You can set `DATABASE_URL` as an environment variable instead of using the `--database-url` parameter.

---