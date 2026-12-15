# liquidation

**Liquidate unsafe positions in the same block as the price update that makes them unsafe. No capital, no gas, no mempool race.**

An open-source liquidation searcher for BEX on the Eureka builder. It watches Aave V3 positions,
and its solver evaluates them inside the block, on the state the oracle update has already
landed in, before anyone outside the builder knows the price moved.

Clone it, build it, replay a cascade against the live builder in minutes.

> **Unaudited, experimental demo. Use at your own risk. Not financial advice, and no profit is guaranteed. You are responsible for following the laws that apply to you.**

## BEX in one minute

BEX, Builder Execution Extensions, lets you run your own logic inside the Eureka builder while
it builds the block. Each request has two parts:

- **Compute.** Your code runs in place, off-chain, in the builder's EVM, on the live state of
  the block being built. It runs again after each bundle the builder places. It never goes on
  chain, so it costs no gas and is not bound by the block gas limit: up to 500M gas per call.
- **Execute.** A small, cheap on-chain transaction that runs the plan the compute returned. The
  builder signs it and places it only when the plan pays more than its gas.

You hold no capital, send no transaction and pay no gas. The profit is paid in the same
transaction: your chosen share to the builder, the rest to you.

Liquidation is one application of BEX, and perhaps the natural one. Every liquidator outside
the builder plays the same game: predict which positions the next oracle update will push
underwater, then race the mempool. With BEX, the evaluation runs on the only state that
matters: the builder's. The update has already landed when your compute reads it. Certainty
instead of prediction, in the same block, before any mempool reactor knows the price moved.

## What this bot does

- Each block, it sends one request per shard of its watch set. A shard is a handful of Aave
  positions sharing one collateral and one debt asset.
- The compute is the solver. It health-checks every position on the block's own state, sizes
  each cover the way Aave will enforce it, and returns the batch as a ready plan, or reverts.
- The execute needs no funds: it borrows the debt asset from a Uniswap pool as swap output,
  repays the positions inside the callback, and repays the pool in the seized collateral. The
  borrow is the sale.

It is a worked example, not an optimal strategy. A searcher's own know-how, in which positions
to watch, how to shard them and when to resize, can turn the same building blocks into a
smarter implementation with an edge.

## The market, measured

The design answers the measured anatomy of the market it enters. Thirty days of mainnet
liquidations, every Aave V3 and Morpho Blue event chain-verified: 5,361 liquidations across
1,187 blocks.

- **It is not a market, it is a weather event.** 94% of Aave liquidations happened in 5 cascade
  days out of 30. The largest two-hour window held 1,507 events, more than the rest of the
  month combined. A liquidation bot's life is weeks of silence punctuated by hours that matter.
  The correct quiet-day behavior is to do nothing, and a compute that reverts is exactly what
  that costs: nothing.
- **Batching is the entry ticket, not an optimization.** 64% of events were inside
  multi-position transactions, up to 45 positions in one sweep. The largest batch measured paid
  0.02 ETH in gas and netted over 6.5 WETH in one transaction.
- **Competition fragments exactly when it matters.** On cascade days the top five winning
  operators held about 20% combined. Throughput capacity is the constraint in a cascade, not
  speed. On quiet days one scavenger held 22% of the thin residue. The scraps are not worth
  fighting for. The cascades have room.
- **Payment is not the battleground.** Median priority fee across the month: 0.00 gwei. Winners
  win by being present with correct machinery, not by outbidding.

## What the solver must know

The cover sizing is the craft core of this recipe, and three of its lessons are in no
documentation. They cost simulations to learn, and they are yours now:

- **Cover is capped by what the collateral can pay.** Aave downscales a liquidation when the
  seizure would exceed the position's collateral. A downscaled liquidation consumes less debt
  than an exact-output borrow expects, and the batch dies unable to repay the pool. The solver
  replicates the inverse arithmetic of `_calculateAvailableCollateralToLiquidate`, so no
  downscaling ever happens.
- **Margin, not knife-edge exactness.** Seizing exactly 100% of a position's collateral depends
  on wei-level rounding that interest accrual moves between solve and execute. A remainder of
  one wei of collateral trips Aave's `MustNotLeaveDust` rule. The solver consumes at most 90%
  of the collateral-backed cover, so both leftovers clear the dust floor by size rather than
  by luck.
- **The execute gas ceiling shapes the batch anatomy.** The builder caps executes at 2M gas. A
  single-position liquidation with its funding swap measures about 1.0M. A two-position batch
  measures 1.97M and dies at the ceiling, because the dominant cost is the tick crossings of
  the funding swap. The BEX-native answer is many small batches across parallel requests, not
  one whale batch. The fragmented-winner anatomy of the measured market says the same thing.

## Quickstart

Every BEX searcher goes through the same four steps.

### 1. Get admitted

Post in [t.me/EurekaBuilder](https://t.me/EurekaBuilder) with your name, your signer address
and one line on what you will build. A signer is any Ethereum address. It signs your requests
and never needs ETH. Use a key that holds nothing else.

### 2. Build and simulate

```bash
# extract solver, executor and replay-shim runtime code
cd contracts && forge script script/RuntimeCode.s.sol && cd ..

# fork-test the contracts against your own mainnet node
cd contracts && ETH_RPC_URL=<your mainnet rpc> forge test && cd ..

# build the bot
cargo build -p bex-liquidation --release

# dry-run the watch set against the live builder
ops/run.sh simulate
```

Without a signer, `ops/run.sh probe` evaluates the watch set against your own node: no builder,
no admission, no cost.

For the full demonstration, `ops/replay.py` replays a cascade against the live builder: once
against the market as it is (the correct refusal) and once per position with the oracle crash
injected through a state override (the money path, accepted). Nothing deploys, nothing lands,
and the simulations cost nothing.

### 3. Run

```bash
ops/run.sh run
```

One request per shard per block. Most blocks the compute reverts NoProfit and nothing happens,
which is the correct use of a quiet market. The bot's job is to be there every block, because
the one block that matters arrives without warning.

### 4. Watch it land

```bash
target/release/bex-liquidation status
```

Your `BatchLiquidated` events, found by your tag.

## The watch set is yours

`watchset/watchset.toml` carries a few large, real, WETH-collateral/USDC-debt positions. Production
means curating your own: discovery over Aave `Borrow` events, collateral composition, sizes
that pay for inclusion. The evidence says cascade readiness is the whole game, and a watch set
of positions that will be underwater when the next leg down arrives is the edge. This recipe
ships no discovery pipeline: the curation is the operator's craft.

## Layout

- `contracts/src/` the executor, the solver, the shared types, the replay shim
- `contracts/test/` fork tests: fabricated cascades against real mainnet state, archive-free
- `bot/` the Rust runtime: watchset in, one request per shard per block
- `watchset/` the curated positions, one pair
- `ops/` the run harness, the node probe and the cascade replay

## License

BSD-3-Clause-Clear, as the cookbook. The files compiled into the executor stay MIT, as their
SPDX headers say.
