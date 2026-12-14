// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {FillSolverV2, NotFillable, HardExclusive} from "../src/FillSolverV2.sol";

contract FillSolverV2Test is Test {
    FillSolverV2 solver;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address swapper = address(0xA11CE);
    address executor = address(0xECEC);
    address exclusive = address(0xC0);

    function setUp() public {
        solver = new FillSolverV2();
        // The gate staticcalls PERMIT2.nonceBitmap; etch minimal code so the call succeeds,
        // then mock it per-test. One byte of code is enough for a staticcall target.
        vm.etch(PERMIT2, hex"00");
    }

    function _check() internal view returns (FillSolverV2.Check memory c) {
        c = FillSolverV2.Check({
            swapper: swapper,
            nonce: 0,
            deadline: block.timestamp + 1000,
            outStart: 1000 ether,
            outEnd: 900 ether,
            decayStart: block.timestamp + 100,
            decayEnd: block.timestamp + 200,
            overrideBps: 0,
            exclusiveFiller: address(0),
            filler: executor,
            blockBased: false
        });
    }

    function _mockNonceFree() internal {
        vm.mockCall(
            PERMIT2,
            abi.encodeWithSignature("nonceBitmap(address,uint256)", swapper, 0),
            abi.encode(uint256(0))
        );
    }

    // ── gate ──

    function test_deadlinePassed_reverts() public {
        FillSolverV2.Check memory c = _check();
        c.deadline = block.timestamp - 1;
        _mockNonceFree();
        vm.expectRevert(NotFillable.selector);
        solver.solve(c);
    }

    function test_nonceBitSet_reverts() public {
        FillSolverV2.Check memory c = _check();
        vm.mockCall(
            PERMIT2,
            abi.encodeWithSignature("nonceBitmap(address,uint256)", swapper, 0),
            abi.encode(uint256(1)) // bit 0 set
        );
        vm.expectRevert(NotFillable.selector);
        solver.solve(c);
    }

    function test_nonceBitHighWord() public {
        FillSolverV2.Check memory c = _check();
        c.nonce = 257; // word 1, bit 1
        vm.mockCall(
            PERMIT2,
            abi.encodeWithSignature("nonceBitmap(address,uint256)", swapper, 1),
            abi.encode(uint256(0))
        );
        // warp past decay so resolution is trivially endAmount
        vm.warp(c.decayEnd + 1);
        uint256 out = solver.solve(c);
        assertEq(out, c.outEnd);
    }

    // ── resolution: no exclusivity ──

    function test_preWindow_flatAtStart() public {
        FillSolverV2.Check memory c = _check();
        _mockNonceFree();
        // now < decayStart: no decay yet
        uint256 out = solver.solve(c);
        assertEq(out, 1000 ether);
    }

    function test_midDecay_interpolatesDown() public {
        FillSolverV2.Check memory c = _check();
        _mockNonceFree();
        vm.warp(c.decayStart + 50); // halfway: 1000 -> 900 over 100s
        uint256 out = solver.solve(c);
        assertEq(out, 950 ether);
    }

    function test_postDecay_flatAtEnd() public {
        FillSolverV2.Check memory c = _check();
        _mockNonceFree();
        vm.warp(c.decayEnd + 50);
        uint256 out = solver.solve(c);
        assertEq(out, 900 ether);
    }

    function test_exactDecayEnd_isEndAmount() public {
        FillSolverV2.Check memory c = _check();
        _mockNonceFree();
        vm.warp(c.decayEnd);
        uint256 out = solver.solve(c);
        assertEq(out, 900 ether);
    }

    function test_risingOutput_interpolatesUp() public {
        FillSolverV2.Check memory c = _check();
        c.outStart = 900 ether;
        c.outEnd = 1000 ether;
        _mockNonceFree();
        vm.warp(c.decayStart + 50);
        uint256 out = solver.solve(c);
        assertEq(out, 950 ether);
    }

    function test_degenerateWindow_flatAtStart() public {
        FillSolverV2.Check memory c = _check();
        c.decayEnd = c.decayStart; // zero-width decay range
        _mockNonceFree();
        vm.warp(c.decayStart + 50);
        uint256 out = solver.solve(c);
        assertEq(out, 1000 ether);
    }

    // ── exclusivity ──

    function test_hardBar_inWindowNoOverride_reverts() public {
        FillSolverV2.Check memory c = _check();
        c.exclusiveFiller = exclusive;
        c.overrideBps = 0;
        _mockNonceFree();
        // now < decayStart: inside the window
        vm.expectRevert(HardExclusive.selector);
        solver.solve(c);
    }

    function test_hardBar_expiresAtDecayStartBoundary() public {
        FillSolverV2.Check memory c = _check();
        c.exclusiveFiller = exclusive;
        c.overrideBps = 0;
        _mockNonceFree();
        // boundary semantics: window applies while clock <= decayStart
        vm.warp(c.decayStart);
        vm.expectRevert(HardExclusive.selector);
        solver.solve(c);
        // one second later the bar is gone and decay has barely started
        vm.warp(c.decayStart + 1);
        uint256 out = solver.solve(c);
        assertEq(out, 999 ether); // 1000 - 100*1/100
    }

    function test_override_scalesUpRoundedUp() public {
        FillSolverV2.Check memory c = _check();
        c.exclusiveFiller = exclusive;
        c.overrideBps = 200; // 2%
        // pick amounts that don't divide cleanly: 3 wei * 10200/10000 = 3.06 -> 4 rounded up
        c.outStart = 3;
        c.outEnd = 3;
        _mockNonceFree();
        uint256 out = solver.solve(c);
        assertEq(out, 4);
    }

    function test_override_notAppliedWhenWeAreExclusive() public {
        FillSolverV2.Check memory c = _check();
        c.exclusiveFiller = executor; // we are the exclusive filler
        c.overrideBps = 200;
        _mockNonceFree();
        uint256 out = solver.solve(c);
        assertEq(out, 1000 ether); // no premium for the exclusive filler
    }

    function test_override_notAppliedAfterWindow() public {
        FillSolverV2.Check memory c = _check();
        c.exclusiveFiller = exclusive;
        c.overrideBps = 200;
        _mockNonceFree();
        vm.warp(c.decayStart + 50);
        uint256 out = solver.solve(c);
        assertEq(out, 950 ether); // plain decay, no premium
    }

    // ── block-based clock ──

    function test_blockBased_usesBlockNumber() public {
        FillSolverV2.Check memory c = _check();
        c.blockBased = true;
        c.decayStart = block.number + 10;
        c.decayEnd = block.number + 20;
        c.outStart = 1000 ether;
        c.outEnd = 900 ether;
        _mockNonceFree();
        vm.roll(block.number + 15); // halfway by blocks
        uint256 out = solver.solve(c);
        assertEq(out, 950 ether);
    }
}
