// SPDX-License-Identifier: BSD-3-Clause-Clear
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {FORK_BLOCK} from "./ForkBlock.sol";
import {ClaimSplit, ClaimPlan} from "../src/ClaimTypes.sol";

interface ISplitMainFork {
    function createSplit(
        address[] calldata accounts,
        uint32[] calldata percentAllocations,
        uint32 distributorFee,
        address controller
    ) external returns (address split);

    function getETHBalance(address account) external view returns (uint256);
}

/// Shared base for the claims fork suites: real SplitMain, fabricated splits.
///
/// The fabrication is deliberately boring: `createSplit` deploys a genuine V1 split on the
/// fork — real clone, real stored hash, real `validSplit` enforcement — and `vm.deal`
/// stands in for the deposit that makes it valuable. Nothing about the mechanic is mocked:
/// the hash check, the internal-balance credit, the withdraw sweep and the fee arithmetic
/// are all the deployed SplitMain's own code. What the harness cannot reproduce is mempool
/// timing, which is the point of the recipe rather than a gap in the test.
abstract contract ClaimsForkTest is Test {
    /// SplitMain V1 on mainnet. Immutable, verified source, the only read the solver makes.
    address constant SPLIT_MAIN = 0x2ed6c4B5dA6378c7897AC67Ba9e43102Feb694EE;

    function setUp() public virtual {
        string memory url = vm.envOr("ETH_RPC_URL", string(""));
        if (bytes(url).length == 0) vm.skip(true);
        vm.createSelectFork(url, FORK_BLOCK);
    }

    /// Deploy a real split on the fork and return it with its watch-set entry. `fee` is the
    /// distributorFee in PERCENTAGE_SCALE units (5000 = 0.5%). Accounts are the canonical
    /// three-recipient fixture, strictly ascending as SplitMain requires.
    function _fabricate(uint32 fee) internal returns (address split, ClaimSplit memory entry) {
        entry.accounts = new address[](3);
        entry.accounts[0] = address(0x1001);
        entry.accounts[1] = address(0x2002);
        entry.accounts[2] = address(0x3003);
        entry.percentAllocations = new uint32[](3);
        entry.percentAllocations[0] = 400_000;
        entry.percentAllocations[1] = 300_000;
        entry.percentAllocations[2] = 300_000;
        entry.distributorFee = fee;
        split = ISplitMainFork(SPLIT_MAIN).createSplit(entry.accounts, entry.percentAllocations, fee, address(0));
        entry.split = split;
    }

    /// Stand in for the deposit that makes a split worth claiming.
    function _fund(address split, uint256 amount) internal {
        vm.deal(split, amount);
    }
}
