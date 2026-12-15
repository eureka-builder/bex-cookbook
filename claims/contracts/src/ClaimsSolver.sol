// SPDX-License-Identifier: BSD-3-Clause-Clear
pragma solidity 0.8.26;

import {ClaimSplit, ClaimPlan} from "./ClaimTypes.sol";

error NoProfit();
error BadParams();

interface ISplitMainView {
    /// Internal + contract ETH balance of `account` — what distributeETH will sweep for a split.
    function getETHBalance(address account) external view returns (uint256);
}

/// Compute-side bounty selection for the claims executor — the compute step of a BEX request.
/// The builder staticcalls it against the live state of the block under construction: a split
/// funded earlier in the same block is visible here, before any mempool watcher could have
/// seen the deposit. That is the whole game. Every distributor outside the builder learns
/// about a funding transfer from a log and submits a transaction; this compute reads the
/// post-transfer state directly and names the split in the same block it became valuable.
/// If nothing clears, it reverts and no execute is signed — the evaluation costs the builder
/// a staticcall and the operator nothing at all.
///
/// The economics are deliberately honest rather than precise. The bounty is exact —
/// balance x distributorFee / PERCENTAGE_SCALE is the same arithmetic SplitMain runs — but
/// the cost side is a model: the operator passes the gas price and modelled execute gas,
/// and the floor is the larger of that and the operator's absolute minimum. The executor's
/// atomic floor is the enforcement that actually binds; the solver's job is to keep
/// obviously empty blocks from costing evaluations, not to be right to the wei.
///
/// Watch-set entries are validated the way SplitMain's `validSplit` modifier will validate
/// them at execute time: at least two accounts, allocations summing to PERCENTAGE_SCALE,
/// strictly ascending unique accounts, fee within the protocol ceiling. Entries that fail
/// any check are skipped here rather than discovered as a simulation revert there. The
/// winning entry's params are re-emitted sorted ascending by account — the only order
/// SplitMain accepts — so a watch set built from unsorted creation calldata still produces
/// executable plans.
///
/// ETH claims only in this recipe: getETHBalance covers native balances, and the executor's
/// payout is ETH. ERC20 splits are the documented extension — distributeERC20 credits the
/// distributor's internal ERC20 balance and withdraw(account, 0, tokens) sweeps it the
/// same way, with the inclusion bar then needing a settlement leg the v1 executor does not
/// carry.
///
/// Reads are confined to SplitMain — one address, cacheable state. What this solver
/// deliberately does not do: no ERC20 balances (v1 scope), no split-hash pre-validation
/// (the executor's distribute reverts cheaply inside simulation when watchset params are
/// stale), no ordering beyond best-bounty (one plan per request; sharding is the operator's
/// watchset layout, not the solver's problem). Craft in the open, alpha left to the operator.
contract ClaimsSolver {
    /// SplitMain's percentage scale: percentAllocations sum to this, distributorFee is a
    /// share of it. 1e6 = 100%.
    uint256 public constant PERCENTAGE_SCALE = 1e6;
    /// Distributor fee ceiling SplitMain enforces: 1e5 = 10%.
    uint256 public constant MAX_DISTRIBUTOR_FEE = 1e5;
    /// Splits evaluated per solve: the watch set is small by construction (fee>0 splits are
    /// rare), and the compute pays for every entry it checks.
    uint256 internal constant MAX_ENTRIES = 64;
    /// Accounts per split: SplitMain has no hard cap, but watch-set hygiene bounds it —
    /// a split with more recipients than this is not worth the compute gas.
    uint256 internal constant MAX_ACCOUNTS = 32;

    address public immutable splitMain;

    constructor(address _splitMain) {
        if (_splitMain == address(0)) revert BadParams();
        splitMain = _splitMain;
    }

    struct SolveParams {
        ClaimSplit[] splits; // the watch set, operator-curated
        uint256 minProfitWei; // the operator's floor: below it, no claim is worth a block slot
        uint256 weiPerGas; // modelled gas price for the cost floor, wei per gas unit
        uint256 executeGas; // modelled execute gas for one distribute+withdraw+pay (operator-measured)
        uint256 builderShareBps;
        address recipient;
        bytes32 tag;
    }

    /// Evaluate the watch set on the block's own state and return the best claim's plan, or
    /// revert NoProfit. Returns the executor's ClaimPlan itself: the builder appends this
    /// return data to the execute selector verbatim, so what the compute encodes is what the
    /// chain runs.
    function solve(SolveParams calldata p) external view returns (ClaimPlan memory) {
        if (p.splits.length == 0 || p.splits.length > MAX_ENTRIES) revert BadParams();
        if (p.builderShareBps > 10_000) revert BadParams();

        uint256 floor = p.minProfitWei;
        uint256 gasFloor = p.weiPerGas * p.executeGas;
        if (gasFloor > floor) floor = gasFloor;

        uint256 bestIdx;
        uint256 bestBounty;
        bool found;
        for (uint256 i; i < p.splits.length; ++i) {
            ClaimSplit calldata s = p.splits[i];
            if (s.split == address(0) || !_wellFormed(s)) continue;
            uint256 bal;
            try ISplitMainView(splitMain).getETHBalance(s.split) returns (uint256 b) {
                bal = b;
            } catch {
                continue; // a split SplitMain cannot price is not this batch's problem
            }
            // The same arithmetic SplitMain runs: fee share of the distributed amount.
            // getETHBalance can exceed amountToSplit by 1 wei of internal dust; the
            // executor's atomic floor absorbs that, so compare bounty to the floor
            // directly: gas is paid inside the same profit measurement at execute time.
            uint256 bounty = bal * s.distributorFee / PERCENTAGE_SCALE;
            if (bounty > floor && (!found || bounty > bestBounty)) {
                found = true;
                bestBounty = bounty;
                bestIdx = i;
            }
        }
        if (!found) revert NoProfit();

        ClaimSplit calldata best = p.splits[bestIdx];
        (address[] memory accounts, uint32[] memory allocs) = _sortedParams(best);
        return ClaimPlan({
            split: best.split,
            accounts: accounts,
            percentAllocations: allocs,
            distributorFee: best.distributorFee,
            minProfit: floor,
            builderShareBps: p.builderShareBps,
            recipient: p.recipient,
            tag: p.tag
        });
    }

    /// SplitMain's `validSplit` checks, minus the on-chain hash comparison the execute
    /// performs anyway: shape, allocation sum, strictly ascending accounts, fee ceiling.
    function _wellFormed(ClaimSplit calldata s) internal pure returns (bool) {
        uint256 n = s.accounts.length;
        if (n < 2 || n > MAX_ACCOUNTS || n != s.percentAllocations.length) return false;
        if (s.distributorFee == 0 || s.distributorFee > MAX_DISTRIBUTOR_FEE) return false;
        uint256 sum;
        for (uint256 i; i < n; ++i) {
            uint256 a = uint256(uint160(s.accounts[i]));
            uint256 p = s.percentAllocations[i];
            if (a == 0 || p == 0) return false;
            if (i > 0 && a <= uint256(uint160(s.accounts[i - 1]))) return false;
            sum += p;
        }
        return sum == PERCENTAGE_SCALE;
    }

    /// Copy params and insertion-sort (account, allocation) pairs ascending by account —
    /// the only order `_hashSplit` + `validSplit` accept. n is bounded by MAX_ACCOUNTS.
    function _sortedParams(ClaimSplit calldata s)
        internal
        pure
        returns (address[] memory accounts, uint32[] memory allocs)
    {
        uint256 n = s.accounts.length;
        accounts = new address[](n);
        allocs = new uint32[](n);
        for (uint256 i; i < n; ++i) {
            accounts[i] = s.accounts[i];
            allocs[i] = s.percentAllocations[i];
        }
        for (uint256 i = 1; i < n; ++i) {
            address keyA = accounts[i];
            uint32 keyP = allocs[i];
            uint256 j = i;
            while (j > 0 && uint256(uint160(accounts[j - 1])) > uint256(uint160(keyA))) {
                accounts[j] = accounts[j - 1];
                allocs[j] = allocs[j - 1];
                unchecked {
                    --j;
                }
            }
            accounts[j] = keyA;
            allocs[j] = keyP;
        }
    }
}
