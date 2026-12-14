// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

error NotFillable();
error HardExclusive();

/// Compute-side gate + execution-time price oracle for a UniswapX fill — the compute step of a
/// BEX request. The builder staticcalls it against live mid-block state; if it reverts, no execute
/// is signed. If it passes, it resolves the order's primary output requirement at this block's
/// own clock and returns it — exactly what the reactor will demand of the filler in the execute
/// that follows in the same block, same timestamp.
///
/// v1 was a pure fillability gate with economics enforced elsewhere. v2 keeps the gate and adds
/// the resolution because the execute can use the exact number: the unwind encoded in the plan
/// is sized at emission time and its output drifts with the market, but the order's price is pure
/// clock math — knowable exactly, for free, at execution time. The returned value is appended raw
/// after the execute's standard args (appendComputeResult); the executor reads it by position and
/// rejects fills whose unwind can no longer cover the requirement, before paying the reactor
/// round-trip for a failure the reactor would have enforced anyway.
///
/// The resolution mirrors DutchDecayLib + ExclusivityLib semantics as the listener models them:
///   - linear interpolation of the primary output between (decayStart, outStart) and
///     (decayEnd, outEnd); flat before decayStart and after decayEnd
///   - while clock <= decayStart (the exclusivity window on mainnet V2), a non-exclusive filler
///     pays the override premium: required scaled up by (10000 + overrideBps) / 10000, rounded up
///   - with overrideBps == 0 and a live exclusive filler, a non-exclusive filler cannot fill at
///     all inside the window — the compute reverts HardExclusive rather than price an impossible
///     fill, so the execute is never attempted and the evaluation stays cheap
///
/// The amounts passed in are the cosigner-adjusted resolution inputs exactly as the listener
/// decoded them (cosigner inputAmount/outputAmounts overrides already applied), so what is
/// resolved here is what the reactor resolves. Multi-output orders are priced on the primary
/// output only — the same scoping as the listener; the reactor still enforces every output at
/// settlement, so the failure direction is safe.
///
/// The gate checks, unchanged from v1:
///   1. Deadline not passed at this exact timestamp.
///   2. The unordered-nonce bit still unset in the swapper's Permit2 bitmap — filling sets it,
///      cancellation sets it, so one bitmap read covers fills, races, and cancels alike.
///
/// Reads only the Permit2 bitmap, so the builder can cache the evaluation until that word or the
/// block clock changes.
contract FillSolverV2 {
    /// Permit2: unordered nonces live in a bitmap keyed by (owner, word), one bit per nonce.
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    struct Check {
        address swapper;
        uint256 nonce;
        uint256 deadline;
        // Resolution inputs for the primary output, cosigner-adjusted exactly as decoded.
        uint256 outStart;
        uint256 outEnd;
        uint256 decayStart;
        uint256 decayEnd;
        uint256 overrideBps;
        address exclusiveFiller;
        /// The executor contract — the filler of record. Override and the hard bar key off
        /// whether the filler is the exclusive one; an exact match means neither applies.
        address filler;
        /// V3/Priority orders decay by block number; V1/V2 by unix timestamp.
        bool blockBased;
    }

    function solve(Check calldata c) external view returns (uint256) {
        if (block.timestamp > c.deadline) revert NotFillable();

        uint256 wordPos = c.nonce >> 8;
        uint256 bit = 1 << (c.nonce & 0xff);
        (bool ok, bytes memory word) = PERMIT2.staticcall(
            abi.encodeWithSignature("nonceBitmap(address,uint256)", c.swapper, wordPos)
        );
        if (!ok || word.length < 32) revert NotFillable();
        if (abi.decode(word, (uint256)) & bit != 0) revert NotFillable();

        uint256 clock = c.blockBased ? block.number : block.timestamp;

        uint256 base;
        if (clock <= c.decayStart || c.decayEnd <= c.decayStart) {
            base = c.outStart;
        } else if (clock >= c.decayEnd) {
            base = c.outEnd;
        } else {
            uint256 span = c.decayEnd - c.decayStart;
            uint256 elapsed = clock - c.decayStart;
            if (c.outStart >= c.outEnd) {
                base = c.outStart - (c.outStart - c.outEnd) * elapsed / span;
            } else {
                base = c.outStart + (c.outEnd - c.outStart) * elapsed / span;
            }
        }

        bool inWindow = clock <= c.decayStart;
        bool weAreExclusive = c.exclusiveFiller == c.filler;
        bool barExists = c.exclusiveFiller != address(0) && !weAreExclusive;
        if (inWindow && barExists) {
            if (c.overrideBps == 0) revert HardExclusive();
            // ExclusivityLib rounds up; match it exactly so the executor never floors below
            // what the reactor will demand.
            base = (base * (10_000 + c.overrideBps) + 9_999) / 10_000;
        }

        return base;
    }
}
