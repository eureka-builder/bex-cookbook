// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {LiquidationExecutor, ProfitBelowPlan, InclusionBarUnpayable} from "../src/LiquidationExecutor.sol";

interface IAavePool {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
    function borrow(address asset, uint256 amount, uint256 interestRateMode, uint16 referralCode, address onBehalfOf) external;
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

interface IDebtToken {
    function balanceOf(address) external view returns (uint256);
}

interface IAaveOracle {
    function getAssetPrice(address asset) external view returns (uint256);
}

interface IWETH9T {
    function deposit() external payable;
    function approve(address spender, uint256 amount) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}

/// Cascade-fabricated fork tests.
///
/// The first version of this suite pinned real cascade blocks and replayed chain-verified
/// specimens. It died of a boring cause: archive depth. Nodes keep limited state history, and a
/// test whose specimens sit behind the retention window is a test that cannot run. So the suite
/// now does what the executor does — it does not care WHY positions are unhealthy. It borrows a
/// real maximally leveraged position on the fork, crashes the oracle price with a mock, and
/// liquidates the result. Deterministic, self-contained, indifferent to archaeology.
///
/// One honest caveat, written down because the numbers would otherwise flatter: the fabricated
/// crash moves Aave's oracle while the funding pool converts at the fork's true market price.
/// Seizure is therefore priced in the batch's favour beyond the honest liquidation bonus. The
/// mechanics under test — seizure, conversion, profit measurement, the inclusion bar — are
/// unaffected; the profit magnitude is not a market forecast.
contract LiquidationExecutorTest is Test {
    address constant AAVE_POOL = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;
    address constant AAVE_ORACLE = 0x54586bE62E3c3580375aE3723C145253060Ca0C2;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    // canonical USDC/WETH 5bps v3 pool; token0 = USDC, so debt-output means zeroForOne = false
    address constant USDC_WETH_POOL = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
    // chain-verified 2026-12-14 via POOL.getReserveData(USDC).variableDebtTokenAddress
    address constant USDC_VARIABLE_DEBT = 0x72E95b8931767C79bA4EeE721354d6E99a61D004;

    LiquidationExecutor executor;
    address recipient = address(0xB0B);
    // the fabricated borrowers: EOAs this test controls entirely
    address user1 = address(0x1111);
    address user2 = address(0x2222);
    address user3 = address(0x3333);

    function setUp() public {
        // Pinned for determinism. Must sit inside the node's state-retention window: on a
        // default erigon changeset window (~10k blocks) refresh it monthly; on a full archive
        // node it never needs touching. The fabricated positions make any recent block work.
        vm.createSelectFork(vm.envString("ETH_RPC_URL"), 26_628_000);
        executor = new LiquidationExecutor(AAVE_POOL, WETH);
    }

    function _borrowMax(address user, uint256 collateralWeth) internal {
        vm.deal(user, collateralWeth);
        vm.startPrank(user);
        IWETH9T(WETH).deposit{value: collateralWeth}();
        IWETH9T(WETH).approve(AAVE_POOL, type(uint256).max);
        IAavePool(AAVE_POOL).supply(WETH, collateralWeth, user, 0);
        (,, uint256 avail,,,) = IAavePool(AAVE_POOL).getUserAccountData(user);
        // borrow 96% of the available base value in USDC; base is 8dp USD, USDC price ~1e8
        uint256 borrowUsdc = avail * 96 / 100 / 1e2 * 1e6 / 1e6; // avail 8dp -> usdc 6dp
        borrowUsdc = avail * 96 / 100 / 100; // 8dp usd to 6dp usdc: divide by 100
        IAavePool(AAVE_POOL).borrow(USDC, borrowUsdc, 2, 0, user);
        vm.stopPrank();
    }

    function _crashOracle(uint256 divisor) internal {
        uint256 real = IAaveOracle(AAVE_ORACLE).getAssetPrice(WETH);
        vm.mockCall(
            AAVE_ORACLE,
            abi.encodeWithSelector(IAaveOracle.getAssetPrice.selector, WETH),
            abi.encode(real / divisor)
        );
    }

    function _usdcDebt(address user) internal view returns (uint256) {
        return IDebtToken(USDC_VARIABLE_DEBT).balanceOf(user);
    }

    function _hf(address user) internal view returns (uint256) {
        (,,,,, uint256 hf) = IAavePool(AAVE_POOL).getUserAccountData(user);
        return hf;
    }

    function _plan(LiquidationExecutor.Position[] memory positions, uint256 debtAmount, uint256 minProfit)
        internal
        view
        returns (LiquidationExecutor.LiqPlan memory)
    {
        return LiquidationExecutor.LiqPlan({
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
        _crashOracle(2); // 50% crash: max-LTV positions go deep underwater
        assertLt(_hf(user1), 1e18, "position now liquidatable");

        // Exact sizing is the solver's craft, mirrored here: the borrow must equal what the
        // batch will actually spend, because every borrowed-but-unused unit still owes the
        // funding pool its conversion. Debt balances are read at the same state the batch runs on.
        uint256 d1 = _usdcDebt(user1);
        uint256 d2 = _usdcDebt(user2);
        require(d1 > 0 && d2 > 0, "positions carry debt");
        LiquidationExecutor.Position[] memory positions = new LiquidationExecutor.Position[](2);
        positions[0] = LiquidationExecutor.Position({user: user1, debtToCover: type(uint256).max});
        positions[1] = LiquidationExecutor.Position({user: user2, debtToCover: type(uint256).max});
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
        _crashOracle(2);
        // user3 never borrowed: stale/decoy position, must be skipped without killing the batch
        LiquidationExecutor.Position[] memory positions = new LiquidationExecutor.Position[](2);
        positions[0] = LiquidationExecutor.Position({user: user3, debtToCover: 1e6});
        positions[1] = LiquidationExecutor.Position({user: user1, debtToCover: type(uint256).max});
        uint256 totalDebt = _usdcDebt(user1) * 10_001 / 10_000 + 1e6;
        executor.execute(_plan(positions, totalDebt, 1));
        assertGt(recipient.balance, 0, "batch survived the decoy");
    }

    function testProfitFloorReverts() public {
        _borrowMax(user1, 100 ether);
        _crashOracle(2);
        LiquidationExecutor.Position[] memory positions = new LiquidationExecutor.Position[](1);
        positions[0] = LiquidationExecutor.Position({user: user1, debtToCover: type(uint256).max});
        // hoist the read: expectRevert binds the next external call, and a staticcall counts
        uint256 exactDebt = _usdcDebt(user1) * 10_001 / 10_000;
        vm.expectRevert(ProfitBelowPlan.selector);
        executor.execute(_plan(positions, exactDebt, 1_000_000 ether));
    }

    function testNoCrashNoBatch() public {
        _borrowMax(user1, 100 ether);
        // no crash: position healthy, every liquidation reverts inside try/catch,
        // nothing seized, pool repayment impossible -> whole batch reverts atomically
        LiquidationExecutor.Position[] memory positions = new LiquidationExecutor.Position[](1);
        positions[0] = LiquidationExecutor.Position({user: user1, debtToCover: type(uint256).max});
        uint256 exactDebt = _usdcDebt(user1);
        vm.expectRevert();
        executor.execute(_plan(positions, exactDebt, 1));
    }
}
