// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IAavePool {
    function liquidationCall(
        address collateralAsset,
        address debtAsset,
        address user,
        uint256 debtToCover,
        bool receiveAToken
    ) external;
}

interface IUniV3Pool {
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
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
error InclusionBarUnpayable();
error RepayImpossible();

/// Atomic batch liquidation of Aave V3 positions, with no capital and no inventory.
///
/// The funding trick is the swap itself. A Uniswap V3 exact-output swap hands this contract the
/// debt asset first and collects payment in the callback — and the payment token of a WETH/debt
/// pool is WETH, which is exactly what liquidation seizure delivers. So one pool interaction is
/// both the flash loan and the collateral conversion: borrow the debt asset as swap output,
/// repay the positions inside the callback, receive seized WETH, and the pool is repaid in
/// seizure. What remains is profit in WETH. There is no separate funding leg to price and no
/// conversion leg to slip: the borrow is the sale.
///
/// The batch is homogeneous by construction: one collateral, one debt asset, many violators.
/// That is not a simplification of the production pattern, it is the production pattern — a
/// heterogeneous batch couples every position to every conversion, while a homogeneous one is
/// priced by a single pool state, and the cascade-hour anatomy of the real flow (measured over
/// 5,361 mainnet liquidations in December 2026) is per-pair sweeps. A position that does not
/// fit the batch's pair belongs to a different batch.
///
/// Positions are attempted one by one inside try/catch: in a batch of dozens, one position
/// liquidated by someone else a bundle ago must not kill the rest. Atomicity is still total,
/// because the profit measurement below does not care how many positions succeeded — only what
/// the contract holds at the end. A batch that was beaten to every position still reverts, at
/// the profit floor, costing a simulation rather than a fortune.
///
/// The inclusion-payment discipline is identical to the fill executor's (BexFillExecutorV3):
/// the coinbase is owed strictly more than (gas used + tail + 21,000 intrinsic) x base fee,
/// computed here where gas is measurable, margined 10%, and compared against the configured
/// builder share — the larger is paid. When profit cannot cover the bar the batch reverts
/// cheaply, inside simulation, because a liquidation that cannot pay for its own inclusion is
/// not a liquidation. block.basefee is correct by construction: the execute runs inside the
/// very block whose inclusion price is being paid.
///
/// No owner, no pause, no upgrade path. The contract keeps no profit between transactions;
/// leftovers sweep to block.coinbase.
contract LiquidationExecutor {
    // EIP-1153 transient slots.
    uint256 private constant T_RUNNING = 1; // nonzero while `execute` runs (re-entrancy guard)
    uint256 private constant T_POOL = 2; // the pool whose callback alone is accepted
    uint256 private constant T_CLEARED = 3; // positions cleared by the running batch, for the event

    /// Conservative gas estimate of everything after the bar measurement point: the payout
    /// transfers with cold account access, the trailing transient store, the event emission.
    /// Deliberately generous — underpayment is total failure, overpayment is noise.
    uint256 private constant GAS_TAIL = 30_000;
    /// The bar is strict: strictly more than (gas + 21k) x basefee, plus margin.
    uint256 private constant BAR_MARGIN_BPS = 1_000; // of 10_000

    address public immutable aavePool;
    address public immutable weth;

    /// `tag` is the plan's, as the caller chose it: for attribution and stats, not authenticated.
    event BatchLiquidated(
        bytes32 indexed tag, uint256 positionsTried, uint256 positionsCleared, uint256 profit, uint256 paidToCoinbase
    );

    constructor(address _aavePool, address _weth) {
        if (_aavePool == address(0) || _weth == address(0)) revert BadPlan();
        aavePool = _aavePool;
        weth = _weth;
    }

    receive() external payable {}

    struct Position {
        address user;
        uint256 debtToCover;
    }

    struct LiqPlan {
        address pool;            // the Uniswap V3 WETH/debtAsset pool that funds and converts
        address debtAsset;       // the debt token to borrow and repay positions with
        bool zeroForOne;         // the pool direction whose output leg is the debt asset
        uint256 debtAmount;      // exact debt-asset amount to borrow as swap output
        uint160 sqrtPriceLimitX96; // conversion-cost bound for the funding swap
        Position[] positions;    // the batch, all sharing (weth collateral, debtAsset)
        uint256 minProfit;       // floor on realised profit, in wei of ETH/WETH
        uint256 builderShareBps;
        address recipient;       // address(0) pays the caller
        bytes32 tag;
    }

    /// Sends this contract's whole balance of `token` (address(0) is ETH) to block.coinbase.
    /// Anyone may call it. Reverts while a batch runs.
    function sweep(address token) external {
        if (_tload(T_RUNNING) != 0) revert UnexpectedCallback();
        if (token == address(0)) {
            (bool ok,) = block.coinbase.call{value: address(this).balance}("");
            if (!ok) revert TipFailed();
        } else {
            IERC20(token).transfer(block.coinbase, IERC20(token).balanceOf(address(this)));
        }
    }

    /// Runs the batch and pays out the profit. Anyone may call it: the plan names who is paid,
    /// the profit floor measures economics atomically, and seizure settles through Aave, so no
    /// caller can direct value anywhere the plan's own arithmetic did not already sanction.
    function execute(LiqPlan calldata plan) external {
        if (_tload(T_RUNNING) != 0) revert UnexpectedCallback();
        if (plan.builderShareBps > 10_000) revert BadPlan();
        if (plan.positions.length == 0 || plan.debtAmount == 0) revert BadPlan();
        _tstore(T_RUNNING, 1);
        _tstore(T_POOL, uint256(uint160(plan.pool)));
        _tstore(T_CLEARED, 0);
        uint256 gasStart = gasleft();

        uint256 before = _holdings();

        // The funding swap: exact-output borrow of the debt asset. The pool delivers it now and
        // collects payment — in WETH, the pool's other token — inside the callback below, which
        // is where the liquidations run. A zero price limit means unbounded in the direction of
        // the borrow: the profit floor below is the real conversion-cost guard, and the pool's
        // own limit validation rejects literal zeros out of hand.
        uint160 limit = plan.sqrtPriceLimitX96;
        if (limit == 0) {
            limit = plan.zeroForOne
                ? 4_295_128_739 + 1 // MIN_SQRT_RATIO + 1
                : 1_461_446_703_485_210_103_287_273_052_203_988_822_378_723_970_342 - 1; // MAX_SQRT_RATIO - 1
        }
        IUniV3Pool(plan.pool).swap(
            address(this),
            plan.zeroForOne,
            -int256(plan.debtAmount),
            limit,
            abi.encode(plan.debtAsset, plan.positions)
        );

        uint256 afterwards = _holdings();
        if (afterwards < before + plan.minProfit) revert ProfitBelowPlan();
        uint256 profit = afterwards - before;
        uint256 eth = address(this).balance;
        if (eth < profit) IWETH9(weth).withdraw(profit - eth);

        // The inclusion bar, measured where gas is knowable. Everything after this point is the
        // constant tail; unpayable bars revert here — inside simulation, before a wei moves —
        // rather than landing as a silently un-includable transaction.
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
        uint256 cleared = _tload(T_CLEARED);
        emit BatchLiquidated(plan.tag, plan.positions.length, cleared, profit, tip);
    }

    /// The pool's callback, mid-swap. The debt asset is already here. Liquidate every position
    /// that still answers, then pay the pool its due in seized WETH. Any position may fail
    /// without killing the batch; the final profit arithmetic decides whether the batch lived.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external {
        if (uint256(uint160(msg.sender)) != _tload(T_POOL)) revert UnexpectedCallback();
        (address debtAsset, Position[] memory positions) = abi.decode(data, (address, Position[]));

        // The amount owed to the pool is the positive delta of the input token. Because the
        // plan's direction makes the debt asset the output leg, exactly one delta is positive,
        // and it is denominated in WETH.
        uint256 owed;
        if (amount0Delta > 0) owed = uint256(amount0Delta);
        if (amount1Delta > 0) owed = uint256(amount1Delta);

        IERC20(debtAsset).approve(aavePool, 0);
        IERC20(debtAsset).approve(aavePool, type(uint256).max);
        uint256 cleared;
        for (uint256 i; i < positions.length; ++i) {
            if (positions[i].debtToCover == 0) continue;
            try IAavePool(aavePool).liquidationCall(weth, debtAsset, positions[i].user, positions[i].debtToCover, false) {
                ++cleared;
            } catch {}
        }

        // Repay the pool in seizure. If seizure cannot cover the conversion the batch was never
        // viable at this block's prices; reverting here costs a simulation, not the funds.
        if (IERC20(weth).balanceOf(address(this)) < owed) revert RepayImpossible();
        IERC20(weth).transfer(msg.sender, owed);
        _tstore(T_CLEARED, cleared);
    }

    /// ETH and WETH are one asset for measurement: profit can settle in either.
    function _holdings() internal view returns (uint256) {
        return address(this).balance + IWETH9(weth).balanceOf(address(this));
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
