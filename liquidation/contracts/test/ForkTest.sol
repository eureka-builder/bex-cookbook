// SPDX-License-Identifier: BSD-3-Clause-Clear
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {FORK_BLOCK} from "./ForkBlock.sol";

interface IAavePool {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
    function borrow(address asset, uint256 amount, uint256 interestRateMode, uint16 referralCode, address onBehalfOf)
        external;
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

/// Shared base for the fork suites: real borrowed positions, mocked crash, deterministic fork.
///
/// The first version of these suites pinned real cascade blocks and replayed chain-verified
/// specimens. It died of a boring cause: archive depth. Nodes keep limited state history, and a
/// test whose specimens sit behind the retention window is a test that cannot run. So the suites
/// now do what the executor does: they do not care WHY positions are unhealthy. They borrow real
/// maximally leveraged positions on the fork, crash the oracle price with a mock, and liquidate
/// the result. Deterministic, self-contained, indifferent to archaeology.
///
/// One honest caveat, written down because the numbers would otherwise flatter: the fabricated
/// crash moves Aave's oracle while the funding pool converts at the fork's true market price.
/// Seizure is therefore priced in the batch's favour beyond the honest liquidation bonus. The
/// mechanics under test — seizure, conversion, profit measurement, the inclusion bar — are
/// unaffected; the profit magnitude is not a market forecast.
abstract contract ForkTest is Test {
    address constant AAVE_POOL = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;
    address constant AAVE_ORACLE = 0x54586bE62E3c3580375aE3723C145253060Ca0C2;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    // canonical USDC/WETH 5bps v3 pool; token0 = USDC, so debt-output means zeroForOne = false
    address constant USDC_WETH_POOL = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
    // chain-verified 2026-12-14 via POOL.getReserveData(USDC).variableDebtTokenAddress
    address constant USDC_VARIABLE_DEBT = 0x72E95b8931767C79bA4EeE721354d6E99a61D004;
    // chain-verified aWETH, the collateral the canonical pair seizes
    address constant A_WETH = 0x4d5F47FA6A74757f35C14fD3a6Ef8E3C9BC514E8;

    function setUp() public virtual {
        string memory url = vm.envOr("ETH_RPC_URL", string(""));
        if (bytes(url).length == 0) vm.skip(true);
        vm.createSelectFork(url, FORK_BLOCK);
    }

    /// Open a maximally leveraged position: supply collateralWeth of WETH, borrow 96% of the
    /// available base value in USDC. Base is 8dp USD, USDC 6dp, and the price is ~1: the
    /// conversion is a division by 100.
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

    /// Scale the oracle's WETH price to numerator/denominator of its real value. The mock is
    /// the whole harness: the executor cannot tell a written price from a landed one.
    function _crashOracle(uint256 numerator, uint256 denominator) internal {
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

    function _usdcDebt(address user) internal view returns (uint256) {
        return IDebtToken(USDC_VARIABLE_DEBT).balanceOf(user);
    }
}
