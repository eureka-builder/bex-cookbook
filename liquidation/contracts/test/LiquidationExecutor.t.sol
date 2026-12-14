// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ForkTest} from "./ForkTest.sol";
import {LiquidationExecutor, ProfitBelowPlan, InclusionBarUnpayable} from "../src/LiquidationExecutor.sol";
import {Position, LiqPlan} from "../src/LiqTypes.sol";

/// Executor fork tests on the fabrication harness: batch profitability, decoy survival,
/// the profit floor and the atomic no-crash refusal.
contract LiquidationExecutorTest is ForkTest {
    LiquidationExecutor executor;
    address recipient = address(0xB0B);
    // the fabricated borrowers: EOAs this test controls entirely
    address user1 = address(0x1111);
    address user2 = address(0x2222);
    address user3 = address(0x3333);

    function setUp() public override {
        super.setUp();
        executor = new LiquidationExecutor(AAVE_POOL, WETH);
    }

    function _plan(Position[] memory positions, uint256 debtAmount, uint256 minProfit)
        internal
        view
        returns (LiqPlan memory)
    {
        return LiqPlan({
            pool: USDC_WETH_POOL,
            debtAsset: USDC,
            zeroForOne: false,
            debtAmount: debtAmount,
            sqrtPriceLimitX96: 0,
            positions: positions,
            minProfit: minProfit,
            builderShareBps: 8_500,
            recipient: recipient,
            tag: bytes32("fabricated-cascade")
        });
    }

    function testBatchLiquidationProfitable() public {
        _borrowMax(user1, 100 ether);
        _borrowMax(user2, 100 ether);
        assertGt(_hf(user1), 1e18, "position starts healthy");
        _crashOracle(1, 2); // 50% crash: max-LTV positions go deep underwater
        assertLt(_hf(user1), 1e18, "position now liquidatable");

        // Exact sizing is the solver's craft, mirrored here: the borrow must equal what the
        // batch will actually spend, because every borrowed-but-unused unit still owes the
        // funding pool its conversion. Debt balances are read at the same state the batch runs on.
        uint256 d1 = _usdcDebt(user1);
        uint256 d2 = _usdcDebt(user2);
        require(d1 > 0 && d2 > 0, "positions carry debt");
        Position[] memory positions = new Position[](2);
        positions[0] = Position({user: user1, debtToCover: type(uint256).max});
        positions[1] = Position({user: user2, debtToCover: type(uint256).max});
        // a touch of headroom for index accrual between the read and the call: same block, cents
        uint256 totalDebt = (d1 + d2) * 10_001 / 10_000;

        uint256 cbBefore = block.coinbase.balance;
        executor.execute(_plan(positions, totalDebt, 1));
        assertGt(recipient.balance, 0, "recipient profited");
        assertGt(block.coinbase.balance, cbBefore, "coinbase paid");
        emit log_named_uint("recipient profit wei", recipient.balance);
        emit log_named_uint("coinbase tip wei", block.coinbase.balance - cbBefore);
        // positions cured or gone
        assertGt(_hf(user1), 1e18, "user1 cured by full liquidation");
    }

    function testHealthyPositionSkipped() public {
        _borrowMax(user1, 100 ether);
        _crashOracle(1, 2);
        // user3 never borrowed: stale/decoy position, must be skipped without killing the batch
        Position[] memory positions = new Position[](2);
        positions[0] = Position({user: user3, debtToCover: 1e6});
        positions[1] = Position({user: user1, debtToCover: type(uint256).max});
        uint256 totalDebt = _usdcDebt(user1) * 10_001 / 10_000 + 1e6;
        executor.execute(_plan(positions, totalDebt, 1));
        assertGt(recipient.balance, 0, "batch survived the decoy");
    }

    function testProfitFloorReverts() public {
        _borrowMax(user1, 100 ether);
        _crashOracle(1, 2);
        Position[] memory positions = new Position[](1);
        positions[0] = Position({user: user1, debtToCover: type(uint256).max});
        // hoist the read: expectRevert binds the next external call, and a staticcall counts
        uint256 exactDebt = _usdcDebt(user1) * 10_001 / 10_000;
        vm.expectRevert(ProfitBelowPlan.selector);
        executor.execute(_plan(positions, exactDebt, 1_000_000 ether));
    }

    function testNoCrashNoBatch() public {
        _borrowMax(user1, 100 ether);
        // no crash: position healthy, every liquidation reverts inside try/catch,
        // nothing seized, pool repayment impossible -> whole batch reverts atomically
        Position[] memory positions = new Position[](1);
        positions[0] = Position({user: user1, debtToCover: type(uint256).max});
        uint256 exactDebt = _usdcDebt(user1);
        vm.expectRevert();
        executor.execute(_plan(positions, exactDebt, 1));
    }
}
