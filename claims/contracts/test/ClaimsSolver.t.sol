// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ClaimsForkTest, ISplitMainFork} from "./ClaimsForkTest.sol";
import {ClaimsSolver, NoProfit, BadParams} from "../src/ClaimsSolver.sol";
import {ClaimSplit, ClaimPlan} from "../src/ClaimTypes.sol";

/// Solver fork tests: bounty arithmetic against real SplitMain state, watch-set hygiene
/// (malformed entries are skipped, not errored), best-of selection, and the honest refusal.
contract ClaimsSolverTest is ClaimsForkTest {
    ClaimsSolver solver;

    function setUp() public override {
        super.setUp();
        solver = new ClaimsSolver(SPLIT_MAIN);
    }

    function _params(ClaimSplit[] memory splits) internal view returns (ClaimsSolver.SolveParams memory) {
        return ClaimsSolver.SolveParams({
            splits: splits,
            minProfitWei: 0.001 ether,
            weiPerGas: 1 gwei,
            executeGas: 250_000,
            builderShareBps: 8_500,
            recipient: address(0xB0B),
            tag: bytes32("solver-test")
        });
    }

    function testFundedSplitYieldsPlan() public {
        (address split, ClaimSplit memory entry) = _fabricate(5_000);
        _fund(split, 10 ether);
        ClaimSplit[] memory splits = new ClaimSplit[](1);
        splits[0] = entry;

        ClaimPlan memory plan = solver.solve(_params(splits));
        assertEq(plan.split, split);
        assertEq(plan.distributorFee, 5_000);
        assertEq(plan.accounts.length, 3);
        // 10 ETH x 0.5% = 0.05 ETH bounty clears the 0.001 ETH floor; the gas model
        // (250k x 1 gwei = 0.00025 ETH) sits below it, so minProfit is the operator floor
        assertEq(plan.minProfit, 0.001 ether);
    }

    function testUnfundedSplitRefuses() public {
        (, ClaimSplit memory entry) = _fabricate(5_000);
        ClaimSplit[] memory splits = new ClaimSplit[](1);
        splits[0] = entry;
        vm.expectRevert(NoProfit.selector);
        solver.solve(_params(splits));
    }

    function testZeroFeeEntrySkipped() public {
        (address split,) = _fabricate(0);
        _fund(split, 10 ether);
        ClaimSplit[] memory splits = new ClaimSplit[](1);
        splits[0] = _entryOf(split, 0);
        vm.expectRevert(NoProfit.selector);
        solver.solve(_params(splits));
    }

    function testUnsortedEntrySkipped() public {
        // creation order is always ascending; an unsorted watch-set row cannot correspond
        // to any real split hash, so the solver drops it rather than emit a doomed plan
        (address split,) = _fabricate(5_000);
        _fund(split, 10 ether);
        ClaimSplit memory bad = _entryOf(split, 5_000);
        (bad.accounts[0], bad.accounts[2]) = (bad.accounts[2], bad.accounts[0]);
        (bad.percentAllocations[0], bad.percentAllocations[2]) = (bad.percentAllocations[2], bad.percentAllocations[0]);
        ClaimSplit[] memory splits = new ClaimSplit[](1);
        splits[0] = bad;
        vm.expectRevert(NoProfit.selector);
        solver.solve(_params(splits));
    }

    function testBestBountyWins() public {
        (address s1, ClaimSplit memory e1) = _fabricate(5_000);
        _fund(s1, 10 ether); // bounty 0.05 ETH
        (address s2, ClaimSplit memory e2) = _fabricate(1_000);
        _fund(s2, 100 ether); // bounty 0.1 ETH — smaller fee, bigger balance, wins
        ClaimSplit[] memory splits = new ClaimSplit[](2);
        splits[0] = e1;
        splits[1] = e2;
        ClaimPlan memory plan = solver.solve(_params(splits));
        assertEq(plan.split, s2);
    }

    function testEmptyWatchsetBadParams() public {
        ClaimSplit[] memory splits = new ClaimSplit[](0);
        vm.expectRevert(BadParams.selector);
        solver.solve(_params(splits));
    }

    function _entryOf(address split, uint32 fee) internal pure returns (ClaimSplit memory e) {
        e.split = split;
        e.accounts = new address[](3);
        e.accounts[0] = address(0x1001);
        e.accounts[1] = address(0x2002);
        e.accounts[2] = address(0x3003);
        e.percentAllocations = new uint32[](3);
        e.percentAllocations[0] = 400_000;
        e.percentAllocations[1] = 300_000;
        e.percentAllocations[2] = 300_000;
        e.distributorFee = fee;
    }
}
