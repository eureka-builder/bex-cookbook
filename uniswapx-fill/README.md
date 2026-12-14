# uniswapx-fill

**Fill UniswapX orders through BEX with no inventory, no mempool race, and no wasted evaluations.**

A reference implementation of intent-order filling on the Eureka builder. It fills Dutch auction
orders atomically: the swapper's own input funds the unwind, the output settles the order, and
the margin is measured and distributed inside the same transaction. The compute resolves the
order's price requirement at the execution block's own clock; the executor rejects any unwind
that under-delivers it, inside its own callback, before a wei moves.

> **Unaudited, experimental demo. Use at your own risk. Not financial advice, and no profit is guaranteed. You are responsible for following the laws that apply to you.**

## Why filling intents is not backrunning

A backrun answers one question, did a price move, on one state, the block so far. An intent
fill answers three questions on two clocks, and most implementations lose the thread at the
seams between them:

1. **Will the order's price clear at the block you target?** Dutch auction decay runs on
   `block.timestamp`. The target block's timestamp is knowable before you send, so this question
   is deterministic arithmetic, not a gamble. Resolve it off-chain and never send for a block
   where the price does not clear. Compute is for what you cannot know ahead, that the order is
   still open and the unwind still pays on the exact mid-block state after the transactions
   ahead of yours.
2. **Is the order still open when your execute runs?** This one cannot be known ahead. Another
   filler may close it one block before your target, or one transaction before yours inside the
   block itself. Only the compute, running on the state so far, can answer it, so it must, and
   it must revert cheaply when the answer is no.
3. **Does the fill pay for its own inclusion?** A request is included only when it pays
   `block.coinbase` strictly more than `(gas used + 21,000) x base fee`, and among passing
   requests the builder prefers the higher payer. Gas used is not knowable before execution,
   so this check cannot live in the plan. It must live inside the execution, where gas is
   measurable.

Every failure mode in the taxonomy below is one of these three questions answered in the wrong
place, at the wrong clock, or not at all.

## The execution-time pricing wire

Dutch auction outputs decay on block timestamps. A plan encoded at send time carries a stale
price by construction: the wire between what you projected and what execution must deliver is
the central design problem of intent filling, and most of the reverting fills on-chain are
deadlines and prices computed at the wrong clock.

This implementation wires the execution-time price end to end:

```
send time        compute (in the builder, on mid-block state)        execute (on-chain)
--------         -------------------------------------------         -----------------
order data  -->  reads the order's decay curve
target block     evaluates it at THIS block's timestamp
                 returns the primary output requirement
                 as the compute result                ---------->    builder appends the
                                                                      32-byte result to the
                                                                      execute calldata
                                                                      executor reads the
                                                                      trailing word and
                                                                      reverts any unwind
                                                                      that under-delivers
```

The trailing word is not a trust assumption. The reactor settles exactly what the order demands
regardless, and the executor measures profit atomically across the whole fill. The wire exists
so a wrong-price unwind fails in the callback, early, cheaply, before profit is at risk,
rather than at settlement.

## The executor's obligations

`contracts/src/BexFillExecutorV3.sol` is the shape the execute side of an intent fill needs
under BEX:

- **Permissionless execute.** The builder's operator signs and sends the transaction, not you.
  The executor must accept the call from anyone, and it must be safe by construction: the plan
  names the recipient, the profit floor, and the builder share, and no caller can redirect a
  wei. There is no owner, no pause, no upgrade path, nothing for a privileged call to capture.
- **Atomic profit measurement.** Realised profit is measured in the payout asset across the
  reactor interaction and reverts below the plan's floor. Capital is never at risk because the
  fill either pays for itself entirely inside one transaction or does not exist.
- **The inclusion bar, enforced where it is measurable.** At entry the executor reads
  `gasleft()`. After the unwind settles, it computes the bar, gas consumed plus a conservative
  constant tail plus the intrinsic 21,000, scaled by the block's own base fee, with margin,
  and pays the coinbase the greater of the bar and the configured profit share. When realised
  profit cannot cover the bar at all, the fill reverts: cheaply, inside simulation, before
  anything moves. A fill that cannot pay for its own inclusion is not a fill. The only choice
  is whether the failure costs an evaluation or costs money.
- **Cheap reverts as a posture.** The builder re-runs your compute every time the state it read
  changes, and each request has a limited evaluation budget before it is dropped. Every revert
  path is therefore early and reads only the state it needs. Reverting is not failure, it is
  the system working. The failure is spending evaluations on requests that could never have
  succeeded.

## Emission discipline: what you send is what the builder thinks of you

The builder admits at most 16 live requests per signer per host, shared across everything that
signer sends. Above the cap, a new request is dropped **without an error**, the intake still
returns a hash, so acceptance tells you nothing about liveness. This makes emission discipline
an economics problem, not a politeness one:

- **One `replacementUuid` per order, rising `replacementSeqNumber` per block.** The next
  block's request replaces the current one instead of consuming a second slot. An order you
  target across several blocks in parallel is an order multiplied against your own cap.
- **Never emit what the deterministic clock already ruled out.** If the price does not clear
  at the target block, the request is evaluation-budget poison: it will revert in compute or
  on-chain, consuming budget against your 16 slots either way. The decay projection is free
  arithmetic. Do it before sending, not after.
- **Gate every emission path, not just the main one.** If your system has more than one road
  to the builder, a fast path at evaluation time, a slow path when a schedule matures, the
  gates belong on every road. An unguarded path will happily emit exactly the requests the
  guarded one correctly refused, and the two will look like a timing mystery until you count
  the doors. (We know. We measured it. It was twenty-two specimens before we counted the
  doors.)
- **Cancel when the order dies.** When an order fills or expires anywhere, cancel your live
  request immediately. A request against a dead order burns evaluations against your cap until
  the builder drops it.

## The failure taxonomy

These are the failure classes of intent filling as measured against live mainnet flow, in the
order you will meet them:

1. **Corpse-targeting.** The order was already filled before your target block arrived. Most
   capture-class flow closes one to two blocks after birth, long before a conservative target.
   Every emission at a dead order is a revert-certain request spending your evaluation budget.
   This is the dominant failure mass: in our first measured corpus it was twenty of twenty-two
   specimens. The fix is knowing which flow is contestable before you aim at it, and cancelling
   fast when anything dies.
2. **The unguarded second door.** Emissions that bypass your own discipline because they travel
   a code path the gates do not cover. The log says the price did not clear; the transaction
   went out anyway. Structural, not incidental, fix it by construction, one gate at every exit.
3. **Silent cap drops.** Requests the intake accepted and the cap silently discarded. No error
   anywhere; the block simply passes. Diagnosable only by replacement discipline and by counting
   what you believe is live against what the builder believes is live.
4. **Inclusion-bar failure.** The fill was real, the order was open, the price cleared, and the
   payment was below `(gas used + 21,000) x base fee`, so the transaction was never includable
   by construction. Simulation passes; the block passes over it. This is the failure you earn
   the right to have only after the first three are fixed, and it is the one the executor's
   in-contract bar enforcement exists to close.
5. **Payment-ordering loss.** Everything correct, and a competing request simply paid more.
   This is the only true auction loss, and it is the rarest class, most flow that looks
   contested was never in an auction at all. Measure the other four classes out of existence
   before tuning payment against this one.

## The request, assembled

One fill request is one order targeted at one block:

```
{
  targetBlock:          N,                     // one block, chosen so the decayed price clears at its clock
  replacementUuid:      uuidv5(signer, orderHash),     // deterministic per order: one uuid, forever
  replacementSeqNumber: N,                     // rising per block: the next target replaces this one
  bex: {
    compute: {
      to:       <derived empty address>,       // keccak256(abi.encode("bex-fill", signer, orderHash,
                                               //   targetBlock))[12:], fresh per target block: the builder
                                               //   drops a request whose compute target has code, a nonce
                                               //   or a balance, so a fixed target is griefable for one wei
      code:     <solver-v2 runtime bytecode>,  // the solver is never deployed, the builder
                                               // runs this code at the target per request
      calldata: encodeCall(                    // solve(SolveCheck), the resolution inputs
        solve,                                 // cosigner-adjusted exactly as decoded, so what
        SolveCheck{                            // the compute resolves is what the reactor resolves
          swapper, nonce, deadline,
          outStart, outEnd, decayStart, decayEnd,
          overrideBps, exclusiveFiller, filler,
          blockBased                           // timestamp or block-number decay clock
        }
      )
    },
    execute: {
      to:         <your deployed executor>,
      selector:   execute(FillPlan),
      prefixArgs: abi.encode(FillPlan{         // order bytes, signature, unwind calldata
                    order, sig, callbackData,  //   [inputApproval:1][outputApproval:1][tycho calldata],
                    minProfit, builderShareBps,//   the profit floor, the builder's share,
                    recipient, tag, orderHash  //   who is paid, attribution
                  })
    }
  }
}
```

The builder assembles the execute calldata as `selector ++ prefixArgs ++ computeResult`, so the
solver's returned requirement arrives as the trailing 32 bytes. The executor reads it by position;
standard decoding of the plan ignores it. The compute runs again whenever the state it read
changes, the nonce bitmap word and the block clock, so a live request re-validates itself
against exactly the changes that can invalidate it, and costs evaluations only when the world
actually moves.

The unwind inside `callbackData` is ordinary tycho router calldata solving input-token to
primary-output-token for the order's input amount, sized at emission time. Its output drifts with
the market, which is exactly why the wire exists: the executor does not trust the unwind to cover
the requirement, it measures that it did, and reverts the fill inside the callback when it did
not.

## What this recipe deliberately does not contain

The contracts, the wire, and the disciplines above are complete enough to build a correct fill
lane. What they cannot contain is the part that makes one lane better than another: which flow
you choose to contest, how you classify orders by who is allowed to fill them and when, how you
project pool state to the target block, what you target and when you ratchet. Those are
measurement-driven deployment choices, and the measurement is the work. The recipes in this
cookbook are building blocks; the edge is yours to build on top of them.

## Layout

```
contracts/
  src/BexFillExecutorV3.sol   the executor: wire, atomic profit, inclusion bar
  src/BexFillExecutorV2.sol   the previous generation, kept for the diff
  src/FillSolverV2.sol        the compute-side solver: fillability + execution-time price
  test/                       forge suites for both generations (28 tests)
```

Run the tests:

```sh
cd contracts && forge test
```

