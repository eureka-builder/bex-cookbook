# Notes for coding agents

Read `README.md` first. This file lists what the recipe enforces. Run every command below from `liquidation/`.

## Build and test

Rust 1.91 or later (`rust-version` in `Cargo.toml`), Foundry and Python 3.11 or later.
Clone with `--recursive`, or run `git submodule update --init` (the contracts depend on forge-std).
CI (`../.github/workflows/ci.yml`) runs these on every PR, except the release build and the fork suites. Run them
before you open a PR, and put the results in the PR body:

```sh
cargo build -p bex-liquidation --release
cargo test --workspace
cargo clippy --all-targets -- -D warnings
cargo fmt --check
cd contracts && forge fmt --check && forge test   # the fork suites skip without ETH_RPC_URL
ETH_RPC_URL=<your mainnet rpc> forge test          # fork suites, pinned at the block in test/ForkBlock.sol
```

Tests live in `bot/tests/` (the wire vectors are pinned in `tests/request.rs`) and in
`contracts/test/` (`*.t.sol`, fork suites extend `ForkTest`). `ops/run.sh` and the bot's code mode
need `contracts/out-runtime/*.hex`, written by `forge script script/RuntimeCode.s.sol` in `contracts/`.
The runtime artifacts are generated, not committed: extract them after any contract change and
verify `git status` shows no contract diff unaccounted for.

## The executor is not pinned (yet)

Unlike the backrun recipe there is no deployed reference executor yet. When one is deployed,
pin its CREATE2 salt, init code hash and address in `contracts/test/` the way
`backrun/contracts/test/Create2Deploy.t.sol` does, and treat the executor sources as frozen
from that block on. Document the deployment in `contracts/README.md`.

## What not to break

- **The wire shape.** `bot/tests/request.rs` pins the request JSON, the signature scheme and
  the uuid derivation. The builder speaks exactly this; a change here is a protocol change.
- **The sizing arithmetic.** The solver replicates Aave's `_calculateAvailableCollateralToLiquidate`
  inverse and consumes at most 90% of collateral-backed cover. Both are load-bearing, both were
  learned from live-builder rejections, and both are documented in the README's craft chapter.
  Do not "simplify" them.
- **The homogeneous batch.** One collateral, one debt asset, one funding pool per batch. A
  heterogeneous batch cannot be priced by a single pool state and breaks the funding invariant.
- **The honest-refusal contract.** The compute reverts NoProfit on a quiet market and that is
  correct behavior, tested as such. Do not turn refusals into errors anywhere in the bot.

## Secrets

`bot.toml`, `watchset.toml` and any signer key material stay out of git. The committed examples
(`bot.example.toml`, `watchset.example.toml`, `ops/example-watchset.json`) carry no keys.
