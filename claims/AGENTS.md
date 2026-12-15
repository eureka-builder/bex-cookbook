# Notes for coding agents

Read `README.md` first. This file lists what the recipe enforces. Run every command below from `claims/`.

## Build and test

Rust 1.91 or later (`rust-version` in `Cargo.toml`), Foundry and Python 3.11 or later.
Clone with `--recursive`, or run `git submodule update --init` (the contracts depend on forge-std).
CI (`../.github/workflows/ci.yml`) runs these on every PR, except the release build and the fork suites. Run them
before you open a PR, and put the results in the PR body:

```sh
cargo build -p bex-claims --release
cargo test --workspace
cargo clippy --all-targets -- -D warnings
cargo fmt --check
cd contracts && forge fmt --check && forge test   # the fork suites skip without ETH_RPC_URL
ETH_RPC_URL=<your mainnet rpc> forge test          # fork suites, pinned at the block in test/ForkBlock.sol
```

Tests live in `bot/tests/` (the wire vectors are pinned in `tests/request.rs`) and in
`contracts/test/` (`*.t.sol`, fork suites extend `ClaimsForkTest`). `ops/run.sh` and the bot's
code mode need `contracts/out-runtime/*.hex`, written by `forge script script/RuntimeCode.s.sol`
in `contracts/`. The runtime artifacts are generated, not committed: extract them after any
contract change and verify `git status` shows no contract diff unaccounted for.

## The executor is not pinned (yet)

There is no deployed reference executor yet. When one is deployed, pin its CREATE2 salt, init
code hash and address in `contracts/test/` the way `backrun/contracts/test/Create2Deploy.t.sol`
does, and treat the executor sources as frozen from that block on. Document the deployment in
`contracts/README.md`.

## What not to break

- **The wire shape.** `bot/tests/request.rs` pins the request JSON, the signature scheme and
  the uuid derivation. The builder speaks exactly this; a change here is a protocol change.
- **The param fidelity.** `ClaimSplit.accounts`/`percentAllocations`/`distributorFee` must
  reproduce the split's stored hash: strictly ascending accounts, allocations summing to
  1e6, fee within the protocol ceiling. The solver validates and re-sorts; the executor
  trusts the plan and lets SplitMain's own checks be the enforcement. Do not "help" the
  executor by sorting there too - a hand-built unsorted plan reverting inside simulation is
  the designed cheap failure.
- **The bounty arithmetic.** The solver's `balance * fee / 1e6` is `_distributeETH`'s own
  formula, and the executor's profit check is a balance delta, because the fee lands as an
  internal `ethBalances` credit that `withdraw` sweeps minus one wei of ledger residue. Both
  are load-bearing.
- **The honest-refusal contract.** The compute reverts NoProfit on a quiet market and that is
  correct behavior, tested as such. Do not turn refusals into errors anywhere in the bot.
- **ETH-only scope.** `distributeERC20` and V2 splits are documented extensions, not
  implemented halves. Do not add them silently; they change the executor's payout path.

## Secrets

`bot.toml`, `watchset.toml` and any signer key material stay out of git. The committed examples
(`bot/bot.example.toml`, `bot/watchset.example.toml`, `watchset/watchset.toml`,
`ops/example-watchset.json`) carry no keys.
