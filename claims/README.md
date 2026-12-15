# claims

**Collect every permissionless 0xSplits distributor bounty in the same block the split becomes funded. No capital, no gas, no mempool race.**

An open-source claims searcher for BEX on the Eureka builder. It watches Ethereum mainnet
V1 splits that pay a distributor fee, and its solver evaluates them inside the block, on the
state a deposit has just landed in, before any log has told the rest of the field.

Clone it, build it, replay a deposit against the live builder in minutes.

> **Unaudited, experimental demo. Use at your own risk. Not financial advice, and no profit is guaranteed. You are responsible for following the laws that apply to you.**

## BEX in one minute

BEX, Builder Execution Extensions, lets you run your own logic inside the Eureka builder while
it builds the block. Each request has two parts:

- **Compute.** Your code runs in place, off-chain, in the builder's EVM, on the live state of
  the block being built. It runs again after each bundle the builder places. It never goes on
  chain, so it costs no gas and is not bound by the block gas limit.
- **Execute.** A small, cheap on-chain transaction that runs the plan the compute returned. The
  builder signs it and places it only when the plan pays more than its gas.

You hold no capital, send no transaction and pay no gas. The profit is paid in the same
transaction: your chosen share to the builder, the rest to you.

Claims are the quietest of the BEX applications, and perhaps the purest. A split becomes
worth claiming the instant a deposit lands on it. Every distributor outside the builder learns
about that deposit from a log and submits a transaction, a minimum of one block late. The
compute reads the post-transfer balance on the state the builder is assembling and names the
split in the same block it became valuable. Certainty instead of prediction, in the same
block, before the field knows.

## What this bot does

- Each block, it sends one request per shard of its watch set. A shard is a handful of V1
  splits carrying a `distributorFee`.
- The compute is the solver. It checks every entry the way SplitMain's own `validSplit`
  modifier will check it at execute time, prices the bounty with the same arithmetic
  `_distributeETH` runs, and returns the best claim as a ready plan, or reverts.
- The execute needs no funds and holds no inventory: one `distributeETH` credits the fee to
  the executor's internal balance, one `withdraw` sweeps it out, and the bounty pays the
  builder share and the operator in the same transaction.

It is a worked example, not an optimal strategy. A searcher's own know-how - which splits to
watch, how fresh the watch set stays, what floor clears their cost model - can turn the same
building blocks into a smarter implementation with an edge.

## The market, measured

The design answers the measured anatomy of the market it enters. A trailing thirty-day scan
of Ethereum mainnet `DistributeETH` events on SplitMain, every event chain-verified (the
scan is a lower bound: upstream RPC range limits truncated some windows):

- **The lane exists and it is busy enough to measure.** At least 112 `DistributeETH`
  distributions in the window, roughly five to six a day, moving at least 7.06 ETH. At least
  63 `DistributeERC20` events alongside, and zero `UpdateSplit` events - splits are created
  with their fee and rarely change it.
- **The fee>0 watch set is enumerable and small.** Of the V1 splits decoded from creation
  transactions in the scan window, roughly a third carry a nonzero `distributorFee`, almost
  all in the 0.1% to 1% band. The overwhelming majority sit at zero balance between deposits:
  the watch set is a tripwire, not a queue.
- **The bounty math is unforgiving, and that is the craft.** The fee is a share of the
  distributed balance, so a bounty only clears inclusion costs when a deposit is large enough.
  The operator's one live claim on record paid roughly $0.47 against $0.06 of gas - real, and
  illustrative: this market pays in the dollars-to-low-hundreds per month for the whole field
  on Ethereum, not in thousands.
- **Competition is fragmented, not absent.** Around seventeen distributor addresses appear in
  the event history with no dominant winner. On V2 splits the top observed bounty was $0.12 -
  the competitive bots already sweep the dust. V1 is where the uncrowded residue lives.

Read honestly: this is a craft recipe in the same tier as liquidation. The machinery is
exact, the market is small, and the difference between a demo and a business is the watch
set's freshness and the operator's cost model - both of which are theirs to tune.

## What the solver must know

Three lessons are in no documentation. They cost simulations to learn, and they are yours now:

- **The params are load-bearing, not advisory.** SplitMain does not store a split's accounts
  and allocations in a readable form; it stores their hash. Every `distributeETH` call must
  reproduce `(accounts, percentAllocations, distributorFee)` exactly, in the one order
  `validSplit` accepts - strictly ascending by account. The watch set carries the full params
  decoded from each split's creation transaction, and the solver re-emits them sorted so a
  sloppy row cannot produce a doomed plan.
- **The bounty is internal until you sweep it.** V1 credits `distributorFee` to the named
  address's *internal* `ethBalances` entry, not to its wallet. The execute names itself as
  distributor and immediately calls `withdraw`, which pays the whole internal balance minus
  the one wei SplitMain always leaves behind. That residue is why the profit check compares
  balances, not events.
- **The economics are a floor, not a forecast.** The solver's bounty arithmetic is exact - it
  is `_distributeETH`'s own formula - but its cost side is a model. The floor is the larger of
  the operator's minimum and a gas-price model, and the executor's atomic inclusion bar is
  the enforcement that actually binds: a bounty that cannot pay for its own inclusion reverts
  inside simulation, before a wei moves.

## Quickstart

Every BEX searcher goes through the same four steps.

### 1. Get admitted

Post in [t.me/EurekaBuilder](https://t.me/EurekaBuilder) with your name, your signer address
and one line on what you will build. A signer is any Ethereum address. It signs your requests
and never needs ETH. Use a key that holds nothing else.

### 2. Build and simulate

```bash
# extract solver and executor runtime code
cd contracts && forge script script/RuntimeCode.s.sol && cd ..

# fork-test the contracts against your own mainnet node
cd contracts && ETH_RPC_URL=<your mainnet rpc> forge test && cd ..

# build the bot
cargo build -p bex-claims --release

# dry-run the watch set against the live builder
ops/run.sh simulate
```

Without a signer, `ops/run.sh probe` evaluates the watch set against your own node: no builder,
no admission, no cost.

For the full demonstration, `ops/replay.py` runs the recipe end to end against the live
builder: once against the market as it is (the correct refusal) and once with a deposit
injected onto the watched split through a state override (the money path, accepted).
Nothing deploys, nothing lands, and the simulations cost nothing.

### 3. Run

```bash
ops/run.sh run
```

One request per shard per block. Most blocks every split is unfunded and the compute reverts
NoProfit, which is the correct use of a quiet market. The bot's job is to be there every
block, because the deposit that matters lands without warning.

Deploy the executor once, permissionlessly, and set `BEX_EXECUTOR` to its address: the
contract has no owner, no pause and no upgrade path, and SplitMain is its only dependency.

### 4. Watch it land

```bash
target/release/bex-claims status
```

Your `Claimed` events, found by your tag.

## The watch set is yours

`watchset/watchset.toml` carries a few real fee>0 splits, decoded from their creation
transactions. Production means regenerating it as the population drifts:
`python3 watchset/generate.py` rebuilds the file from a bounty-scan database and an archive
RPC, and curating means deciding which splits are worth the compute's attention - larger
historical depositors first, stale dead splits dropped. Unlike the liquidation watch set,
discovery here is complete: every V1 split on Ethereum is enumerable from `CreateSplit`
events, so the edge is not finding them but pricing them well.

## Scope, honestly

- **Ethereum mainnet, V1 SplitMain only.** V2 splits pay through a different path (the
  split wallet's own `distribute`, with pull-model warehouse credit for the fee) and other
  chains need their own builder relationships. Both are documented extensions, not silent
  gaps.
- **ETH claims only.** `distributeERC20` credits the fee in internal ERC20 balances the same
  way, but collecting one inside the same transaction needs a settlement leg this executor
  does not carry.
- **The market is small.** The measured chapter above is the whole truth: this recipe
  demonstrates the BEX claims pattern exactly, and whether it pays depends on the operator's
  watch set and cost model, not on anything hidden in the code.

## Layout

- `contracts/src/` the executor, the solver, the shared types
- `contracts/test/` fork tests: fabricated splits through the real `createSplit`, archive-free
- `bot/` the Rust runtime: watchset in, one request per shard per block
- `watchset/` the curated splits plus the generator that rebuilds them
- `ops/` the run harness, the node probe and the deposit replay

## License

BSD-3-Clause-Clear, as the cookbook.
