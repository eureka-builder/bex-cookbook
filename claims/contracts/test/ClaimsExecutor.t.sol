// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ClaimsForkTest, ISplitMainFork} from "./ClaimsForkTest.sol";
import {ClaimsExecutor, BadPlan, ProfitBelowPlan} from "../src/ClaimsExecutor.sol";
import {ClaimsSolver} from "../src/ClaimsSolver.sol";
import {ClaimSplit, ClaimPlan} from "../src/ClaimTypes.sol";

/// Executor fork tests on the fabrication harness: a funded split pays the bounty through
/// the real distribute -> internal-credit -> withdraw path, the profit floor binds
/// atomically, and malformed plans revert before a wei moves.
contract ClaimsExecutorTest is ClaimsForkTest {
    ClaimsExecutor executor;
    ClaimsSolver solver;
    // deterministic fresh address: no code, no balance, nobody's counterparty on mainnet
    address recipient = address(uint160(uint256(keccak256("claims-recipe-recipient"))));

    function setUp() public override {
        super.setUp();
        executor = new ClaimsExecutor(SPLIT_MAIN);
        solver = new ClaimsSolver(SPLIT_MAIN);
    }

    function _plan(ClaimSplit memory entry, uint256 minProfit) internal view returns (ClaimPlan memory) {
        return ClaimPlan({
            split: entry.split,
            accounts: entry.accounts,
            percentAllocations: entry.percentAllocations,
            distributorFee: entry.distributorFee,
            minProfit: minProfit,
            builderShareBps: 8_500,
            recipient: recipient,
            tag: bytes32("fabricated-deposit")
        });
    }

    function testFundedSplitPaysBounty() public {
        (address split, ClaimSplit memory entry) = _fabricate(5_000); // 0.5%
        _fund(split, 10 ether);
        // the bounty the chain will actually pay: 10 ETH x 0.5% = 0.05 ETH, minus the
        // 1-wei residue _withdraw always leaves in the internal ledger
        uint256 expectedBounty = 10 ether * 5_000 / 1e6;

        uint256 cbBefore = block.coinbase.balance;
        uint256 rBefore = recipient.balance;
        executor.execute(_plan(entry, 1));

        uint256 paid = (recipient.balance - rBefore) + (block.coinbase.balance - cbBefore);
        assertEq(paid, expectedBounty - 1, "bounty accounted to the wei");
        // the split's proxy balance was flushed into SplitMain; nothing distributable remains
        assertEq(ISplitMainFork(SPLIT_MAIN).getETHBalance(split), 0, "split drained");
    }

    function testUnsortedParamsRevertInsideSimulation() public {
        // a watch-set entry whose params are not ascending fails SplitMain's own checks;
        // the executor does not re-sort — sorting is the solver's job — so this reverts
        // cheaply, exactly as a stale watch-set entry would inside the builder's simulation
        (, ClaimSplit memory entry) = _fabricate(5_000);
        _fund(entry.split, 10 ether);
        // reverse the account order while keeping the pairing: hash no longer matches
        (entry.accounts[0], entry.accounts[2]) = (entry.accounts[2], entry.accounts[0]);
        (entry.percentAllocations[0], entry.percentAllocations[2]) =
        (entry.percentAllocations[2], entry.percentAllocations[0]);
        vm.expectRevert();
        executor.execute(_plan(entry, 1));
    }

    function testEmptySplitReverts() public {
        (, ClaimSplit memory entry) = _fabricate(5_000);
        // no deposit: distribute credits a zero fee, withdraw underflows on the empty
        // internal balance — the claim dies inside the same atomic transaction
        assertEq(ISplitMainFork(SPLIT_MAIN).getETHBalance(entry.split), 0);
        vm.expectRevert();
        executor.execute(_plan(entry, 1));
    }

    function testProfitFloorReverts() public {
        (, ClaimSplit memory entry) = _fabricate(5_000);
        _fund(entry.split, 10 ether);
        vm.expectRevert(ProfitBelowPlan.selector);
        executor.execute(_plan(entry, 1_000_000 ether));
    }

    function testBadPlansRevert() public {
        (, ClaimSplit memory entry) = _fabricate(5_000);
        _fund(entry.split, 10 ether);

        ClaimPlan memory p = _plan(entry, 1);
        p.builderShareBps = 10_001;
        vm.expectRevert(BadPlan.selector);
        executor.execute(p);

        p = _plan(entry, 1);
        p.split = address(0);
        vm.expectRevert(BadPlan.selector);
        executor.execute(p);

        p = _plan(entry, 1);
        p.accounts = new address[](0);
        p.percentAllocations = new uint32[](0);
        vm.expectRevert(BadPlan.selector);
        executor.execute(p);
    }

    /// The wire contract the whole recipe stands on: the builder staticcalls `solve`, takes
    /// its raw return data, and appends it to the `execute` selector verbatim. This test
    /// reproduces that byte-for-byte — `planData` is the solver's actual returndata, not a
    /// re-encoding — and proves the executor runs what the compute emitted.
    function testSolverPlanExecutesVerbatim() public {
        (, ClaimSplit memory entry) = _fabricate(5_000);
        _fund(entry.split, 10 ether);
        ClaimsSolver.SolveParams memory params = ClaimsSolver.SolveParams({
            splits: _splitsOf(entry),
            minProfitWei: 1,
            weiPerGas: 1 gwei,
            executeGas: 250_000,
            builderShareBps: 8_500,
            recipient: recipient,
            tag: bytes32("e2e")
        });

        (bool solved, bytes memory planData) = address(solver).staticcall(abi.encodeCall(ClaimsSolver.solve, (params)));
        require(solved, "solve reverted");
        bytes memory execCalldata = abi.encodePacked(ClaimsExecutor.execute.selector, planData);

        uint256 cbBefore = block.coinbase.balance;
        uint256 rBefore = recipient.balance;
        (bool ran, bytes memory ret) = address(executor).call(execCalldata);
        require(ran, string(ret));

        uint256 paid = (recipient.balance - rBefore) + (block.coinbase.balance - cbBefore);
        assertEq(paid, 10 ether * 5_000 / 1e6 - 1, "bounty accounted to the wei");
        assertEq(ISplitMainFork(SPLIT_MAIN).getETHBalance(entry.split), 0, "split drained");
    }

    function _splitsOf(ClaimSplit memory entry) internal pure returns (ClaimSplit[] memory splits) {
        splits = new ClaimSplit[](1);
        splits[0] = entry;
    }
}
