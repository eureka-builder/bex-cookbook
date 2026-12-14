# liquidation/contracts

The executor, the solver and the fork suites that prove them against real mainnet state.

## Files

| File | What it is |
| --- | --- |
| `src/LiquidationExecutor.sol` | The atomic batch executor: flash-swap-funded, one collateral/debt/pool per batch, per-position try/catch, profit measured in the transaction, coinbase paid the greater of the builder share and the inclusion bar. |
| `src/LiquidationSolver.sol` | The compute: health evaluation, close-factor sizing, collateral-cap inverse arithmetic, 90% margin consumption. Returns the executor's `LiqPlan` encoded. |
| `src/LiqTypes.sol` | `Position` and `LiqPlan`, shared so the solver's return type is the executor's calldata type. |
| `src/CrashOracleShim.sol` | The replay instrument only: a shim installed over the Aave oracle through simulation state overrides. Never deployed, never part of production. |
| `script/RuntimeCode.s.sol` | Extracts runtime bytecode of solver, executor and shim into `out-runtime/*.hex`. |
| `test/LiquidationExecutor.t.sol` | Fork suite: fabricated cascade, batch liquidation, healthy-position skipping, profit floor. |
| `test/LiquidationSolver.t.sol` | Fork suite: close-factor band, no-crash refusal, batch assembly, unhealthy-only selection. |
| `test/CascadeSimulation.t.sol` | The integration proof: solver output drives executor input end-to-end in one fork test. |

## The fork suites fabricate their cascades

The tests do not depend on archive archaeology. They open real max-LTV positions on the fork,
swap in a mock oracle that crashes the collateral price, and liquidate. The executor does not
care why positions are unhealthy, so the mechanism under test is exact, and the suites run
against any mainnet node with no archive-depth requirement. The pinned fork block is in
`test/ForkBlock.sol`; move it forward deliberately, never casually, since specimen positions
are opened at that block.

## Profit magnitudes in test output are artifacts

The fabricated crash rewrites the oracle while the funding pool keeps real market prices, so
seizure is priced at the crashed oracle and conversion happens at the uncrashed pool. That
inverts in a real cascade, where the pool leads the oracle down. The mechanics the suites
prove are exact; the ETH magnitudes they print are not a forecast.
