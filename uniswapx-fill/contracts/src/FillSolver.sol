// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

error NotFillable();

/// Compute-side fillability gate for a UniswapX fill — the compute step of a BEX request. The
/// builder staticcalls it against live mid-block state; if it reverts, no execute is signed.
///
/// The gate answers exactly one question: can this order still be filled right now. It deliberately
/// knows nothing about profitability. Economics are enforced exactly, twice, elsewhere: the bot only
/// emits a request for orders its own pipeline evaluated profitable, and the executor measures
/// realised profit atomically and reverts below the plan's floor — a false positive here costs one
/// evaluation, never money. That trade keeps this contract tiny, cheap, and correct, and the
/// evaluation budget question (how much cheap-revert gating is polite) is a conversation with the
/// builder operator rather than a guess baked into math that cannot see the whole route anyway.
///
/// Two checks, both cheap, both exact:
///
///   1. Deadline not passed at this exact timestamp.
///   2. The unordered-nonce bit still unset in the swapper's Permit2 bitmap — the on-chain truth of
///      "still open": filling sets the bit, and cancellation sets it too, so this one bitmap read
///      covers fills, races, and cancels alike.
///
/// Reads only the Permit2 bitmap, so the builder can cache the evaluation until that word changes.
contract FillSolver {
    /// Permit2: unordered nonces live in a bitmap keyed by (owner, word), one bit per nonce.
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    struct Check {
        address swapper;
        uint256 nonce;
        uint256 deadline;
    }

    function solve(Check calldata c) external view {
        if (block.timestamp > c.deadline) revert NotFillable();

        uint256 wordPos = c.nonce >> 8;
        uint256 bit = 1 << (c.nonce & 0xff);
        (bool ok, bytes memory word) = PERMIT2.staticcall(
            abi.encodeWithSignature("nonceBitmap(address,uint256)", c.swapper, wordPos)
        );
        if (!ok || word.length < 32) revert NotFillable();
        if (abi.decode(word, (uint256)) & bit != 0) revert NotFillable();
    }
}
