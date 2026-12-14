// SPDX-License-Identifier: BSD-3-Clause-Clear
pragma solidity 0.8.26;

error NoProfit();
error BadParams();

interface IAavePoolView {
    function getUserAccountData(address user)
        external
        view
        returns (
            uint256 totalCollateralBase,
            uint256 totalDebtBase,
            uint256 availableBorrowsBase,
            uint256 currentLiquidationThreshold,
            uint256 ltv,
            uint256 healthFactor
        );
}

interface IDebtTokenView {
    function balanceOf(address) external view returns (uint256);
}

interface IAaveOracleView {
    function getAssetPrice(address asset) external view returns (uint256);
}

/// Compute-side batch assembly for the liquidation executor — the compute step of a BEX request.
/// The builder staticcalls it against the live state of the block under construction: positions
/// are evaluated on the prices the block actually holds, after whatever oracle update landed
/// earlier in it. That is the whole game. Every liquidator outside the builder predicts which
/// positions the next update will push under; this compute reads the update already placed and
/// knows. If nothing clears, it reverts and no execute is signed — the evaluation costs the
/// builder a staticcall and the operator nothing at all.
///
/// The assembly steps:
///   1. Health-check every watched user on the pool's own accounting. Positions at or above
///      water are skipped, not fatal: in a cascade the watch set always holds the merely sick
///      beside the dying.
///   2. For each liquidatable user, the exact debt from the variable-debt token, and the cover:
///      the full debt when the health factor is below Aave's full-close threshold, half of it
///      otherwise — mirroring the close factor the pool will enforce at settlement.
///   3. Profit is estimated honestly, because estimation is all a compute can do: seizure is
///      the covered debt's oracle value scaled by the liquidation bonus, the cost is the same
///      debt converted at the oracle price plus the pool fee and the operator's slippage
///      allowance. Oracle and pool part ways in a real cascade, so the estimate is deliberately
///      conservative and the executor's atomic floor is the enforcement that actually binds —
///      the solver's job is to keep obviously empty batches from costing evaluations, not to
///      be right to the wei.
///   4. The batch is capped: gas per liquidation is bounded, and the measured anatomy of the
///      production flow is per-pair sweeps of at most a few dozen positions.
///
/// The returned plan is the executor's LiqPlan encoding exactly, ready to be appended into the
/// execute calldata. Reads are confined to the pool, the oracle, and the debt token — all state
/// the builder can cache against until those words change.
///
/// What this solver deliberately does not do: no cross-asset batches (the executor is
/// homogeneous by design), no oracle-price sanity bounds (the floor covers it), no position
/// ordering inside the batch beyond input order (the operator curates the watch set by size,
/// and in a cascade everything pays). Craft in the open, alpha left to the operator.
contract LiquidationSolver {
    /// Aave closes half the debt of a position whose health factor sits at or above this, and
    /// all of it below — the CLOSE_FACTOR_HF_THRESHOLD of the pool, in ray-less 1e18 terms.
    uint256 internal constant FULL_CLOSE_HF = 0.95e18;
    /// Positions per batch at most: measured mainnet batches reach the mid-forties; cap lower,
    /// because the compute pays for every position it checks.
    uint256 internal constant MAX_BATCH = 32;

    address public immutable aavePool;
    address public immutable aaveOracle;
    address public immutable weth;
    address public immutable variableDebtToken;

    constructor(address _aavePool, address _aaveOracle, address _weth, address _variableDebtToken) {
        if (_aavePool == address(0) || _aaveOracle == address(0) || _weth == address(0) || _variableDebtToken == address(0)) {
            revert BadParams();
        }
        aavePool = _aavePool;
        aaveOracle = _aaveOracle;
        weth = _weth;
        variableDebtToken = _variableDebtToken;
    }

    struct SolveParams {
        address[] users;          // the watch set, operator-curated, largest-first
        address pool;             // the funding Uniswap V3 WETH/debtAsset venue
        address debtAsset;        // the debt asset of the batch (its variable debt token is immutable)
        bool zeroForOne;          // funding-swap direction, operator-verified against the pool
        uint256 debtDecimals;     // the debt asset's decimals (6 for the majors): the estimate's unit conversion
        uint256 bonusBps;         // liquidation bonus of the collateral, e.g. 500 for 5%
        uint256 conversionBps;    // slippage allowance over oracle-value conversion, incl. pool fee
        uint256 minProfitWei;     // the operator's floor: below it, no batch is worth a block slot
        uint256 weiPerGas;        // gas-cost coverage the plan must clear, wei per modelled gas unit
        uint256 executeGas;       // modelled execute gas for the batch at cap (operator-measured)
        uint16 builderShareBps;
        address recipient;
        bytes32 tag;
    }

    struct PositionOut {
        address user;
        uint256 debtToCover;
    }

    /// Evaluate the watch set on the block's own state and assemble the batch, or revert
    /// NoProfit. Returns the executor's plan fields as a tuple the request wiring appends.
    function solve(SolveParams calldata p)
        external
        view
        returns (
            PositionOut[] memory positions,
            uint256 totalCover,
            uint256 profit,
            uint256 minProfit
        )
    {
        if (p.users.length == 0 || p.users.length > MAX_BATCH) revert BadParams();
        if (p.bonusBps > 2_000 || p.conversionBps > 2_000) revert BadParams();
        if (p.debtDecimals > 18) revert BadParams();

        uint256 wethPrice = IAaveOracleView(aaveOracle).getAssetPrice(weth); // 8dp USD per WETH
        uint256 debtPrice = IAaveOracleView(aaveOracle).getAssetPrice(p.debtAsset);

        positions = new PositionOut[](p.users.length);
        uint256 n;
        for (uint256 i; i < p.users.length; ++i) {
            address user = p.users[i];
            uint256 hf;
            try IAavePoolView(aavePool).getUserAccountData(user) returns (
                uint256 cb, uint256 db, uint256 ab, uint256 lt, uint256 ltv, uint256 hfOut
            ) {
                (cb, db, ab, lt, ltv); // unused; the health factor is the whole question
                hf = hfOut;
            } catch { // solhint-disable-line no-empty-blocks
                continue; // a user the pool cannot even price is not this batch's problem
            }
            if (hf >= 1e18) continue;
            uint256 debt = IDebtTokenView(variableDebtToken).balanceOf(user);
            if (debt == 0) continue;
            // the cover mirrors the pool's close factor: everything below the full-close
            // threshold, half otherwise — rounded up so the call never under-covers by one wei
            uint256 cover = hf < FULL_CLOSE_HF ? debt : (debt + 1) / 2;
            positions[n++] = PositionOut(user, cover);
            totalCover += cover;
        }
        if (n == 0) revert NoProfit();

        // compact the array
        assembly {
            mstore(positions, n)
        }

        // Honest estimation, deliberately conservative. Debt amounts carry the asset's own
        // decimals; oracle prices are 8dp USD per whole token, so scaling to 18dp WETH units
        // runs through 10^(18 - debtDecimals). Both sides of the comparison scale alike, but
        // the profit magnitude depends on it absolutely, so the conversion is exact.
        uint256 scale = 10 ** (18 - p.debtDecimals);
        uint256 baseWeth = totalCover * scale * debtPrice / wethPrice;
        uint256 seizureWeth = baseWeth * (10_000 + p.bonusBps) / 10_000;
        uint256 costWeth = baseWeth * (10_000 + p.conversionBps) / 10_000;
        if (seizureWeth <= costWeth) revert NoProfit();
        profit = seizureWeth - costWeth;

        minProfit = p.minProfitWei;
        uint256 gasFloor = p.weiPerGas * p.executeGas;
        if (gasFloor > minProfit) minProfit = gasFloor;
        if (profit < minProfit) revert NoProfit();
    }
}
