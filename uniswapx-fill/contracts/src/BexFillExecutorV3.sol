// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IReactor {
    function executeWithCallback(SignedOrder calldata order, bytes calldata callbackData) external payable;
}

struct SignedOrder {
    bytes order;
    bytes sig;
}

struct OrderInfo {
    address reactor;
    address swapper;
    uint256 nonce;
    uint256 deadline;
    address additionalValidationContract;
    bytes additionalValidationData;
}

struct InputToken {
    address token;
    uint256 amount;
    uint256 maxAmount;
}

struct OutputToken {
    address token;
    uint256 amount;
    address recipient;
}

struct ResolvedOrder {
    OrderInfo info;
    InputToken input;
    OutputToken[] outputs;
    bytes sig;
    bytes32 hash;
}

interface IERC20 {
    function approve(address spender, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

interface IWETH9 {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
    function balanceOf(address account) external view returns (uint256);
}

error TipFailed();
error RemainderFailed();
error UnexpectedCallback();
error ProfitBelowPlan();
error BadPlan();
error FillReverted(bytes reason);
error UnwindBelowRequired();
error InclusionBarUnpayable();

/// v3 of the BEX fill executor: v2's fill mechanics and execution-time price wire unchanged,
/// plus the inclusion-payment discipline the builder measures inclusion by (Eureka guidance
/// 2026-12-13): a request is included only when it pays block.coinbase more than
/// (gas used + 21,000) x base fee, and among several passing requests the higher payer wins.
///
/// v2 paid the coinbase a fixed share of realised profit and never measured the bar. When the
/// share fell below the bar — thin margins, spiked base fee, heavy unwind — the transaction was
/// un-includable by construction: simulation passed, acceptance returned a hash, and the block
/// silently passed it over. v3 computes the bar inside execution, where gas is measurable: the
/// coinbase is paid max(builderShare, bar), and when profit cannot cover the bar at all the fill
/// reverts — cheaply, inside simulation, exactly the posture the builder's evaluation budgets
/// reward. A fill that cannot pay for its own inclusion is not a fill; the only question is
/// whether the failure costs an evaluation or costs money.
///
/// The bar arithmetic: gasleft() is read at entry; after the unwind settles, the gas consumed
/// so far plus a conservative constant tail (the two payout transfers, the trailing tstore and
/// event — measured generously because a contract coinbase with logic in receive() is
/// unbounded) plus the transaction's intrinsic 21,000 is scaled by the block's own base fee and
/// margined 10% — the bar is a strictly-more-than relation, and estimation error must resolve
/// in the overpayment direction because underpayment is total failure while overpayment is
/// noise. block.basefee is correct here by construction: the execute runs inside the very block
/// whose inclusion price is being paid.
///
/// v1/v2 mechanics, unchanged: the swapper's input arrives before the callback and funds the
/// outputs through the unwind encoded in the plan's callback data. Realised profit is measured
/// atomically in ETH + WETH and reverts below the plan's floor; the builder's payment goes to
/// block.coinbase, the rest to the plan's recipient. No owner, no pause; leftovers sweep to
/// block.coinbase.
contract BexFillExecutorV3 {
    // EIP-1153 transient slots.
    uint256 private constant T_RUNNING = 1; // nonzero while `execute` runs (re-entrancy guard)
    uint256 private constant T_REQUIRED = 2; // the wired execution-time requirement, for the callback

    /// Conservative gas estimate of everything after the bar measurement point: two payout
    /// transfers with cold account access, the trailing transient store, the event emission.
    /// Deliberately generous — see the bar arithmetic note above.
    uint256 private constant GAS_TAIL = 30_000;
    /// The bar is strict: pay strictly more than (gas + 21k) x basefee. 10% margin, on top of
    /// the deliberately generous tail.
    uint256 private constant BAR_MARGIN_BPS = 1_000; // of 10_000

    address public immutable reactor;
    address public immutable tychoRouter;
    address public immutable weth;

    /// `tag` is the plan's, as the caller chose it: for attribution and stats, not authenticated.
    event FillExecuted(
        bytes32 indexed orderHash, bytes32 indexed tag, uint256 inputAmount, uint256 profit, uint256 paidToCoinbase
    );

    constructor(address _reactor, address _tychoRouter, address _weth) {
        if (_reactor == address(0) || _tychoRouter == address(0) || _weth == address(0)) revert BadPlan();
        reactor = _reactor;
        tychoRouter = _tychoRouter;
        weth = _weth;
    }

    receive() external payable {}

    struct FillPlan {
        bytes order;            // the SignedOrder's order bytes, exactly as broadcast
        bytes sig;              // the swapper's signature
        bytes callbackData;     // [inputApproval:1][outputApproval:1][tycho unwind calldata]
        uint256 minProfit;      // floor on realised profit, in wei of ETH/WETH
        uint256 builderShareBps;
        address recipient;      // address(0) pays the caller
        bytes32 tag;
        bytes32 orderHash;        // the order's hash, for attribution: emitted, not authenticated
    }

    /// Sends this contract's whole balance of `token` (address(0) is ETH) to block.coinbase, so a
    /// leftover never stays stuck. Anyone may call it. Reverts while a fill runs.
    function sweep(address token) external {
        if (_tload(T_RUNNING) != 0) revert UnexpectedCallback();
        if (token == address(0)) {
            (bool ok,) = block.coinbase.call{value: address(this).balance}("");
            if (!ok) revert TipFailed();
        } else {
            IERC20(token).transfer(block.coinbase, IERC20(token).balanceOf(address(this)));
        }
    }

    /// Runs the plan's fill and pays out the profit. Anyone may call it: the plan names who is paid.
    ///
    /// The builder assembles the calldata as selector ++ prefixArgs ++ computeResult, so the final
    /// 32 bytes of calldata are the compute-resolved primary output requirement at this block's
    /// clock. Standard decoding of `plan` ignores the trailing word. In a direct non-BEX call the
    /// final word is instead the tail of the plan encoding — an arbitrary value. Both failure
    /// directions of such a misread are safe: a large value reverts the fill, a small one degrades
    /// the early floor to v1 behaviour, and in neither case can money move wrongly, because the
    /// reactor enforces exact settlement and the profit floor measures economics atomically.
    function execute(FillPlan calldata plan) external {
        if (_tload(T_RUNNING) != 0) revert UnexpectedCallback();
        if (plan.builderShareBps > 10_000) revert BadPlan();
        _tstore(T_RUNNING, 1);
        uint256 gasStart = gasleft();

        uint256 requiredOut;
        assembly {
            requiredOut := calldataload(sub(calldatasize(), 32))
        }
        _tstore(T_REQUIRED, requiredOut);

        uint256 before = _holdings();
        SignedOrder memory signedOrder = SignedOrder(plan.order, plan.sig);
        IReactor(reactor).executeWithCallback(signedOrder, plan.callbackData);
        uint256 afterwards = _holdings();

        if (afterwards < before + plan.minProfit) revert ProfitBelowPlan();
        uint256 profit = afterwards - before;
        uint256 eth = address(this).balance;
        if (eth < profit) IWETH9(weth).withdraw(profit - eth);

        // The inclusion bar, measured where gas is knowable. Everything after this point is the
        // constant tail; the bar uses the strict relation with margin, and unpayable bars revert
        // the fill here — inside simulation, before a wei moves — rather than landing as a
        // silently un-includable transaction.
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
        emit FillExecuted(plan.orderHash, plan.tag, 0, profit, tip);
    }

    /// Called by the reactor inside executeWithCallback. Input tokens are already here: the unwind
    /// turns them into what the outputs demand, and the margin stays in this contract.
    /// callbackData layout mirrors the production filler: [inputApproval:1][outputApproval:1][tychoCalldata].
    function reactorCallback(ResolvedOrder[] memory resolvedOrders, bytes memory callbackData) external {
        if (msg.sender != reactor) revert UnexpectedCallback();
        if (resolvedOrders.length != 1) revert BadPlan();
        ResolvedOrder memory order = resolvedOrders[0];

        bool inputApprovalNeeded = uint8(callbackData[0]) == 1;
        bool outputApprovalNeeded = uint8(callbackData[1]) == 1;
        bytes memory tychoCalldata = new bytes(callbackData.length - 2);
        for (uint256 i; i < callbackData.length - 2; ++i) tychoCalldata[i] = callbackData[i + 2];

        if (inputApprovalNeeded) {
            IERC20(order.input.token).approve(tychoRouter, type(uint256).max);
        }

        // The execution-time floor: how much of the primary output token the unwind must add to
        // this contract. Measured as a balance increase across the router call, so a residual
        // already sitting here neither counts toward delivery nor is demanded twice. ETH and WETH
        // are one asset: a native-output unwind may terminate in either.
        address outToken = order.outputs[0].token;
        uint256 outBefore = outToken == address(0)
            ? address(this).balance + IWETH9(weth).balanceOf(address(this))
            : IERC20(outToken).balanceOf(address(this));

        (bool success, bytes memory result) = tychoRouter.call(tychoCalldata);
        if (!success) revert FillReverted(result);

        uint256 outAfter = outToken == address(0)
            ? address(this).balance + IWETH9(weth).balanceOf(address(this))
            : IERC20(outToken).balanceOf(address(this));
        uint256 delivered = outAfter > outBefore ? outAfter - outBefore : 0;
        if (delivered < _tload(T_REQUIRED)) revert UnwindBelowRequired();

        if (outputApprovalNeeded) {
            OutputToken memory output = order.outputs[0];
            if (output.token != address(0)) {
                IERC20(output.token).approve(reactor, type(uint256).max);
            }
        }
        // Native ETH outputs: the reactor cannot pull ETH, so it must receive the owed amount
        // directly. The unwind is expected to leave enough native balance here (it can unwrap);
        // otherwise we unwrap WETH to cover the difference.
        uint256 nativeOwed = 0;
        for (uint256 i; i < order.outputs.length; ++i) {
            if (order.outputs[i].token == address(0)) nativeOwed += order.outputs[i].amount;
        }
        if (nativeOwed != 0) {
            uint256 ethHere = address(this).balance;
            if (ethHere < nativeOwed) IWETH9(weth).withdraw(nativeOwed - ethHere);
            (bool ok,) = payable(reactor).call{value: nativeOwed}("");
            if (!ok) revert FillReverted("");
        }
    }

    function _holdings() private view returns (uint256) {
        return address(this).balance + IWETH9(weth).balanceOf(address(this));
    }

    function _tload(uint256 slot) private view returns (uint256 v) {
        assembly {
            v := tload(slot)
        }
    }

    function _tstore(uint256 slot, uint256 v) private {
        assembly {
            tstore(slot, v)
        }
    }
}
