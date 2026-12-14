// SPDX-License-Identifier: BSD-3-Clause-Clear
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {LiquidationSolver, NoProfit} from "../src/LiquidationSolver.sol";

interface IAavePool {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
    function borrow(address asset, uint256 amount, uint256 interestRateMode, uint16 referralCode, address onBehalfOf) external;
    function getUserAccountData(address user)
        external
        view
        returns (uint256, uint256, uint256, uint256, uint256, uint256 healthFactor);
}

interface IAaveOracle {
    function getAssetPrice(address asset) external view returns (uint256);
}

interface IWETH9T {
    function deposit() external payable;
    function approve(address spender, uint256 amount) external returns (bool);
}

interface IDebtToken {
    function balanceOf(address) external view returns (uint256);
}

/// Solver tests on the same fabrication harness as the executor's: real borrowed positions,
/// mocked crash, deterministic fork. The solver never sees a real cascade in testing either —
/// it does not need to, for the same reason: health is health.
contract LiquidationSolverTest is Test {
    address constant AAVE_POOL = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;
    address constant AAVE_ORACLE = 0x54586bE62E3c3580375aE3723C145253060Ca0C2;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant USDC_VARIABLE_DEBT = 0x72E95b8931767C79bA4EeE721354d6E99a61D004;
    address constant USDC_WETH_POOL = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;

    LiquidationSolver solver;
    address user1 = address(0x1111);
    address user2 = address(0x2222);
    address user3 = address(0x3333);

    function setUp() public {
        vm.createSelectFork(vm.envString("ETH_RPC_URL"), 26_628_000);
        solver = new LiquidationSolver(AAVE_POOL, AAVE_ORACLE, WETH, USDC_VARIABLE_DEBT);
    }

    function _borrowMax(address user, uint256 collateralWeth) internal {
        vm.deal(user, collateralWeth);
        vm.startPrank(user);
        IWETH9T(WETH).deposit{value: collateralWeth}();
        IWETH9T(WETH).approve(AAVE_POOL, type(uint256).max);
        IAavePool(AAVE_POOL).supply(WETH, collateralWeth, user, 0);
        (,, uint256 avail,,,) = IAavePool(AAVE_POOL).getUserAccountData(user);
        IAavePool(AAVE_POOL).borrow(USDC, avail * 96 / 100 / 100, 2, 0, user);
        vm.stopPrank();
    }

    function _crashTo(uint256 numerator, uint256 denominator) internal {
        uint256 real = IAaveOracle(AAVE_ORACLE).getAssetPrice(WETH);
        vm.mockCall(
            AAVE_ORACLE,
            abi.encodeWithSelector(IAaveOracle.getAssetPrice.selector, WETH),
            abi.encode(real * numerator / denominator)
        );
    }

    function _hf(address user) internal view returns (uint256) {
        (,,,,, uint256 hf) = IAavePool(AAVE_POOL).getUserAccountData(user);
        return hf;
    }

    function _params(address[] memory users) internal view returns (LiquidationSolver.SolveParams memory) {
        return LiquidationSolver.SolveParams({
            users: users,
            pool: USDC_WETH_POOL,
            debtAsset: USDC,
            zeroForOne: false,
            debtDecimals: 6,
            bonusBps: 500,
            conversionBps: 100,
            minProfitWei: 0.001 ether,
            weiPerGas: 0,
            executeGas: 2_500_000,
            builderShareBps: 8_500,
            recipient: address(0xB0B),
            tag: bytes32("solver-test")
        });
    }

    function testSolveAssemblesFullCloseBatch() public {
        _borrowMax(user1, 100 ether);
        _borrowMax(user2, 100 ether);
        _crashTo(1, 2); // 50% — deep underwater, full close territory
        assertLt(_hf(user1), 0.95e18, "in full-close band");

        address[] memory users = new address[](2);
        users[0] = user1;
        users[1] = user2;
        (LiquidationSolver.PositionOut[] memory positions, uint256 totalCover, uint256 profit,) =
            solver.solve(_params(users));

        assertEq(positions.length, 2, "both positions assembled");
        uint256 d1 = IDebtToken(USDC_VARIABLE_DEBT).balanceOf(user1);
        uint256 d2 = IDebtToken(USDC_VARIABLE_DEBT).balanceOf(user2);
        assertEq(positions[0].debtToCover, d1, "full debt covered in full-close band");
        assertEq(totalCover, d1 + d2, "total matches");
        assertGt(profit, 0, "profit estimate positive");
    }

    function testSolveSkipsHealthyAndUnpriced() public {
        _borrowMax(user1, 100 ether);
        _crashTo(1, 2);
        address[] memory users = new address[](3);
        users[0] = user3; // never borrowed — unpriced, skipped
        users[1] = user1; // underwater — assembled
        users[2] = user2; // never borrowed either
        (LiquidationSolver.PositionOut[] memory positions,,,) = solver.solve(_params(users));
        assertEq(positions.length, 1, "only the dying");
        assertEq(positions[0].user, user1);
    }

    function testNoProfitWithoutCrash() public {
        _borrowMax(user1, 100 ether);
        address[] memory users = new address[](1);
        users[0] = user1;
        vm.expectRevert(NoProfit.selector);
        solver.solve(_params(users));
    }

    function testHalfCloseInMildBand() public {
        _borrowMax(user1, 100 ether);
        // land the crash precisely in the half-close band: target hf 0.97e18
        uint256 hf0 = _hf(user1);
        require(hf0 > 1e18, "starts healthy");
        // hf scales linearly in the collateral price: crash price ratio = 0.97e18 / hf0
        uint256 real = IAaveOracle(AAVE_ORACLE).getAssetPrice(WETH);
        vm.mockCall(
            AAVE_ORACLE,
            abi.encodeWithSelector(IAaveOracle.getAssetPrice.selector, WETH),
            abi.encode(real * 97e16 / hf0)
        );
        uint256 hf = _hf(user1);
        assertGt(hf, 0.95e18, "above full-close threshold");
        assertLt(hf, 1e18, "below water");

        address[] memory users = new address[](1);
        users[0] = user1;
        (LiquidationSolver.PositionOut[] memory positions,,,) = solver.solve(_params(users));
        uint256 debt = IDebtToken(USDC_VARIABLE_DEBT).balanceOf(user1);
        assertEq(positions[0].debtToCover, (debt + 1) / 2, "half close in the mild band");
    }
}
