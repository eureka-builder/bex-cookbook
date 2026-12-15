// SPDX-License-Identifier: BSD-3-Clause-Clear
pragma solidity 0.8.26;

/// One watched split and the parameters its distribute call must reproduce. SplitMain
/// validates these against the split hash on-chain, so they are not advisory: stale params
/// revert inside simulation, cheaply.
struct ClaimSplit {
    address split;
    address[] accounts;
    uint32[] percentAllocations;
    uint32 distributorFee;
}

/// What the compute returns and the executor runs: the winning split's full parameter set
/// plus the economics of the payout. One struct, one encoding — the builder appends the
/// compute return data to the execute selector verbatim.
struct ClaimPlan {
    address split;
    address[] accounts;
    uint32[] percentAllocations;
    uint32 distributorFee;
    uint256 minProfit; // floor on realised bounty, wei of ETH
    uint256 builderShareBps;
    address recipient; // address(0) pays the caller
    bytes32 tag;
}
