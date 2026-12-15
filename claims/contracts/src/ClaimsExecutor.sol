// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ClaimPlan} from "./ClaimTypes.sol";

interface ISplitMain {
    /// Distributes the split's ETH balance to its accounts and credits `distributorFee`
    /// of it to `distributorAddress`'s internal balance. Reverts when the params do not
    /// reproduce the split's stored hash — the cheap failure mode for a stale watch set.
    function distributeETH(
        address split,
        address[] calldata accounts,
        uint32[] calldata percentAllocations,
        uint32 distributorFee,
        address distributorAddress
    ) external;

    /// Sweeps an account's entire internal ETH balance to that account. `withdrawETH` is a
    /// flag, not an amount: any nonzero value withdraws everything (SplitMain leaves 1 wei
    /// behind by design). Reverts when the internal balance is zero.
    function withdraw(address account, uint256 withdrawETH, address[] calldata tokens) external;
}

error TipFailed();
error RemainderFailed();
error UnexpectedCallback();
error ProfitBelowPlan();
error BadPlan();
error InclusionBarUnpayable();

/// Atomic 0xSplits V1 distributor-bounty claims, with no capital and no inventory.
///
/// The whole mechanic is two calls on SplitMain. `distributeETH` pays the split's accounts
/// their shares and credits the distributor fee to the caller-named address's internal
/// balance; `withdraw` then sweeps that internal balance to the account itself. Naming this
/// contract as distributorAddress and then withdrawing as itself closes the loop inside
/// one transaction: the bounty lands here, measured, before any payout leaves.
///
/// There is no funding leg, no conversion leg, and no capital at risk: the fee is minted
/// by the distribution itself. What can go wrong is only staleness — a watch-set entry
/// whose params no longer hash-match the split reverts inside `distributeETH`, inside
/// simulation, before a wei moves. A split funded and claimed by someone else between
/// solve and execute leaves a zero balance; the profit floor catches that the same way.
///
/// The inclusion-payment discipline is identical to the liquidation and fill executors:
/// the coinbase is owed strictly more than (gas used + tail + 21,000 intrinsic) x base fee,
/// computed here where gas is measurable, margined 10%, and compared against the configured
/// builder share — the larger is paid. When the bounty cannot cover the bar the claim
/// reverts cheaply, inside simulation, because a bounty that cannot pay for its own
/// inclusion is not a bounty. block.basefee is correct by construction: the execute runs
/// inside the very block whose inclusion price is being paid.
///
/// No owner, no pause, no upgrade path. The contract keeps no profit between transactions;
/// leftovers sweep to block.coinbase.
contract ClaimsExecutor {
    // EIP-1153 transient slots.
    uint256 private constant T_RUNNING = 1; // nonzero while `execute` runs (re-entrancy guard)

    /// Conservative gas estimate of everything after the bar measurement point: the payout
    /// transfers with cold account access, the trailing transient store, the event emission.
    /// Deliberately generous — underpayment is total failure, overpayment is noise.
    uint256 private constant GAS_TAIL = 40_000;
    /// The bar is strict: strictly more than (gas + 21k) x basefee, plus margin.
    uint256 private constant BAR_MARGIN_BPS = 1_000; // of 10_000

    address public immutable splitMain;

    /// `tag` is the plan's, as the caller chose it: for attribution and stats, not authenticated.
    event Claimed(bytes32 indexed tag, address indexed split, uint256 bounty, uint256 paidToCoinbase);

    constructor(address _splitMain) {
        if (_splitMain == address(0)) revert BadPlan();
        splitMain = _splitMain;
    }

    receive() external payable {}

    /// Sends this contract's whole ETH balance to block.coinbase. Anyone may call it.
    /// Reverts while a claim runs.
    function sweep() external {
        if (_tload(T_RUNNING) != 0) revert UnexpectedCallback();
        (bool ok,) = block.coinbase.call{value: address(this).balance}("");
        if (!ok) revert TipFailed();
    }

    /// Runs the claim and pays out the bounty. Anyone may call it: the plan names who is
    /// paid, the profit floor measures economics atomically, and the fee settles through
    /// SplitMain's own accounting, so no caller can direct value anywhere the plan's own
    /// arithmetic did not already sanction.
    function execute(ClaimPlan calldata plan) external {
        if (_tload(T_RUNNING) != 0) revert UnexpectedCallback();
        if (plan.builderShareBps > 10_000) revert BadPlan();
        if (plan.split == address(0) || plan.accounts.length == 0) revert BadPlan();
        _tstore(T_RUNNING, 1);
        uint256 gasStart = gasleft();

        uint256 before = address(this).balance;

        // Credit the fee to this contract's internal balance, then sweep it out. The
        // distributorAddress is always this contract: the plan's economics were computed
        // against exactly this fee share, and naming anyone else would pay them instead.
        ISplitMain(splitMain)
            .distributeETH(plan.split, plan.accounts, plan.percentAllocations, plan.distributorFee, address(this));
        ISplitMain(splitMain).withdraw(address(this), 1, new address[](0));

        uint256 after_ = address(this).balance;
        if (after_ < before + plan.minProfit) revert ProfitBelowPlan();
        uint256 profit = after_ - before;

        // The inclusion bar, measured where gas is knowable. Everything after this point is
        // the constant tail; unpayable bars revert here — inside simulation, before a wei
        // moves — rather than landing as a silently un-includable transaction.
        uint256 gasUsed = gasStart - gasleft();
        uint256 shareTip = profit * plan.builderShareBps / 10_000;
        uint256 barTip = (gasUsed + GAS_TAIL + 21_000) * block.basefee * (10_000 + BAR_MARGIN_BPS) / 10_000;
        uint256 tip = shareTip > barTip ? shareTip : barTip;
        if (tip >= profit) revert InclusionBarUnpayable();

        // Both payouts run with the re-entrancy guard still set: neither payee can re-enter.
        if (tip != 0) {
            (bool ok,) = block.coinbase.call{value: tip}("");
            if (!ok) revert TipFailed();
        }
        if (profit != tip) {
            address payee = plan.recipient == address(0) ? msg.sender : plan.recipient;
            (bool ok,) = payee.call{value: profit - tip}("");
            if (!ok) revert RemainderFailed();
        }
        _tstore(T_RUNNING, 0);
        emit Claimed(plan.tag, plan.split, profit, tip);
    }

    function _tload(uint256 slot) internal view returns (uint256 v) {
        assembly {
            v := tload(slot)
        }
    }

    function _tstore(uint256 slot, uint256 v) internal {
        assembly {
            tstore(slot, v)
        }
    }
}
