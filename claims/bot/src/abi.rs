//! The contract ABI the bot uses: `ClaimSplit` and `ClaimPlan` of `contracts/src/ClaimTypes.sol`,
//! the `ClaimsSolver` compute input and the `ClaimsExecutor` function and event,
//! and the custom errors the bot names.
use alloy::sol;

sol! {
    struct ClaimSplit {
        address split;
        address[] accounts;
        uint32[] percentAllocations;
        uint32 distributorFee;
    }

    struct ClaimPlan {
        address split;
        address[] accounts;
        uint32[] percentAllocations;
        uint32 distributorFee;
        uint256 minProfit;
        uint256 builderShareBps;
        address recipient;
        bytes32 tag;
    }

    /// Mirrors `SolveParams` in `contracts/src/ClaimsSolver.sol`, field for field.
    struct SolveParams {
        ClaimSplit[] splits;
        uint256 minProfitWei;
        uint256 weiPerGas;
        uint256 executeGas;
        uint256 builderShareBps;
        address recipient;
        bytes32 tag;
    }

    error NoProfit();
    error BadParams();
    error ProfitBelowPlan();
    error BadPlan();
    error InclusionBarUnpayable();
    error TipFailed();
    error RemainderFailed();
    error UnexpectedCallback();

    interface IClaimsSolver {
        function solve(SolveParams params) external view returns (ClaimPlan memory);
    }

    interface IClaimsExecutor {
        function execute(ClaimPlan plan) external;
        /// `tag`: the sender's self-declared label (`request::tag`), not authenticated.
        /// `bounty` and `paidToCoinbase` are the non-indexed words of the event data.
        event Claimed(bytes32 indexed tag, address indexed split, uint256 bounty, uint256 paidToCoinbase);
    }
}
