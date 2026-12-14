// SPDX-License-Identifier: BSD-3-Clause-Clear
pragma solidity 0.8.26;

/// The types the solver and executor share. The wire design depends on this being the whole
/// story: the compute returns abi.encode of one LiqPlan, the builder appends that return data
/// to the execute selector, and the bytes that land are exactly execute(plan). One struct, one
/// encoding, no translation layer — the same shape the backrun recipe uses.
struct Position {
    address user;
    uint256 debtToCover;
}

struct LiqPlan {
    address pool; // the Uniswap V3 WETH/debtAsset pool that funds and converts
    address debtAsset; // the debt token to borrow and repay positions with
    bool zeroForOne; // the pool direction whose output leg is the debt asset
    uint256 debtAmount; // exact debt-asset amount to borrow as swap output
    uint160 sqrtPriceLimitX96; // conversion-cost bound for the funding swap; zero means unbounded
    Position[] positions; // the batch, all sharing (weth collateral, debtAsset)
    uint256 minProfit; // floor on realised profit, in wei of ETH/WETH
    uint256 builderShareBps;
    address recipient; // address(0) pays the caller
    bytes32 tag;
}
