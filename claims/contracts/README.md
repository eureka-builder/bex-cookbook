# claims/contracts

The executor, the solver and the fork suites that prove them against real mainnet state.

## Files

| File | What it is |
| --- | --- |
| `src/ClaimsExecutor.sol` | The atomic claim executor: one `distributeETH` + one `withdraw` on SplitMain V1, profit measured in the transaction, coinbase paid the greater of the builder share and the inclusion bar. |
| `src/ClaimsSolver.sol` | The compute: watch-set hygiene mirroring SplitMain's `validSplit`, per-split bounty arithmetic identical to `_distributeETH`, best-of selection, sorted-param re-emission. Returns the executor's `ClaimPlan` encoded. |
| `src/ClaimTypes.sol` | `ClaimSplit` and `ClaimPlan`, shared so the solver's return type is the executor's calldata type. |
| `script/RuntimeCode.s.sol` | Extracts runtime bytecode of solver and executor into `out-runtime/*.hex`. |
| `test/ClaimsExecutor.t.sol` | Fork suite: funded-split payout to the wei, unsorted-param revert, empty-split revert, profit floor, malformed plans. |
| `test/ClaimsSolver.t.sol` | Fork suite: plan assembly, honest refusal, entry hygiene, best-bounty selection. |
| `test/ClaimsForkTest.sol` | Shared base: real SplitMain on a pinned fork, splits fabricated through the real `createSplit`. |

## The fork suites fabricate their splits

The tests do not depend on archive archaeology or on any particular live split surviving.
They call the real `createSplit` on the fork — a genuine V1 split with a real stored hash —
then `vm.deal` the deposit that makes it worth claiming. The hash check, the internal
`ethBalances` credit, the `withdraw` sweep and the fee arithmetic are all the deployed
SplitMain's own code; nothing about the mechanic is mocked. The pinned fork block is in
`test/ForkBlock.sol`; move it forward deliberately, in one commit, never casually.

## ETH claims only

`distributeERC20` credits the distributor's internal ERC20 balance the same way, and
`withdraw(account, 0, tokens)` sweeps it — but collecting an ERC20 bounty inside the same
transaction needs a settlement leg this executor does not carry. The solver reads
`getETHBalance` only. ERC20 is the documented extension, not a silent gap.

## Sorting is the solver's job

SplitMain accepts split params in exactly one order: strictly ascending by account, because
`_hashSplit` is order-sensitive and `validSplit` enforces the ordering. The solver
re-emits the winning entry sorted; the executor trusts the plan and lets SplitMain's own
checks be the enforcement. A hand-built unsorted plan reverts inside simulation — cheap,
by design.
