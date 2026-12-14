// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {
    BexFillExecutorV3,
    SignedOrder,
    ResolvedOrder,
    OrderInfo,
    InputToken,
    OutputToken,
    UnwindBelowRequired,
    ProfitBelowPlan,
    InclusionBarUnpayable
} from "../src/BexFillExecutorV3.sol";

contract MockERC20 {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (allowance[from][msg.sender] != type(uint256).max) {
            allowance[from][msg.sender] -= amount;
        }
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// WETH-shaped mock: ERC20 plus deposit/withdraw moving real ETH, so the executor's
/// ETH+WETH profit measurement and unwrap-for-payout path are exercised honestly.
contract MockWETH {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function deposit() external payable {
        balanceOf[msg.sender] += msg.value;
    }

    function withdraw(uint256 amount) external {
        balanceOf[msg.sender] -= amount;
        (bool ok,) = msg.sender.call{value: amount}("");
        require(ok, "withdraw send");
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (allowance[from][msg.sender] != type(uint256).max) {
            allowance[from][msg.sender] -= amount;
        }
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    receive() external payable {}
}

/// Stands in for the tycho router: consumes input, produces output token.
contract MockRouter {
    function unwind(address input, uint256 consume, address output, uint256 produce) external {
        if (consume != 0) {
            MockWETH(payable(input)).transferFrom(msg.sender, address(this), consume);
        }
        if (produce != 0) {
            MockWETH(payable(output)).mint(msg.sender, produce);
        }
    }
}

/// Stands in for the UniswapX reactor, output denominated in the executor's WETH token so
/// the margin measures as profit in the executor's own accounting units.
contract DirectReactor {
    MockWETH public inputToken;
    MockWETH public outputToken;
    uint256 public inputAmount;
    uint256 public outputAmount;

    function seed(MockWETH _in, MockWETH _out, uint256 _inAmt, uint256 _outAmt) external {
        inputToken = _in;
        outputToken = _out;
        inputAmount = _inAmt;
        outputAmount = _outAmt;
    }

    function executeWithCallback(SignedOrder calldata, bytes calldata callbackData) external payable {
        inputToken.mint(msg.sender, inputAmount);

        ResolvedOrder[] memory orders = new ResolvedOrder[](1);
        orders[0] = ResolvedOrder({
            info: OrderInfo({
                reactor: address(this),
                swapper: address(0xA11CE),
                nonce: 0,
                deadline: block.timestamp + 1000,
                additionalValidationContract: address(0),
                additionalValidationData: ""
            }),
            input: InputToken({token: address(inputToken), amount: inputAmount, maxAmount: inputAmount}),
            outputs: _outs(address(outputToken), outputAmount),
            sig: "",
            hash: bytes32(0)
        });

        BexFillExecutorV3(payable(msg.sender)).reactorCallback(orders, callbackData);

        outputToken.transferFrom(msg.sender, address(0xBEEF), outputAmount);
    }

    function _outs(address token, uint256 amount) internal pure returns (OutputToken[] memory outs) {
        outs = new OutputToken[](1);
        outs[0] = OutputToken({token: token, amount: amount, recipient: address(0xBEEF)});
    }
}

contract BexFillExecutorV3Test is Test {
    BexFillExecutorV3 executor;
    DirectReactor reactor;
    MockWETH tokenIn;
    MockWETH weth;
    MockRouter router;

    // input 100, required output 95, unwind produces 96 — margin 1 ether of profit in WETH terms
    uint256 constant IN = 100 ether;
    uint256 constant OUT = 95 ether;
    uint256 constant PRODUCE = 96 ether;
    uint256 constant MARGIN = 1 ether;

    address constant CB = address(0xC01BBA5E);
    address constant RECIP = address(0xCAFE);

    function setUp() public {
        tokenIn = new MockWETH();
        weth = new MockWETH();
        router = new MockRouter();
        reactor = new DirectReactor();
        executor = new BexFillExecutorV3(address(reactor), address(router), address(weth));
        reactor.seed(tokenIn, weth, IN, OUT);
        // fund the weth mock so withdraw() can always pay out real ETH
        vm.deal(address(weth), 100 ether);
        vm.coinbase(CB);
    }

    /// Builder-assembled calldata: standard plan encoding, compute word appended raw.
    function _buildCall(uint256 produce, uint256 requiredOut, uint256 minProfit, uint256 shareBps)
        internal
        view
        returns (bytes memory)
    {
        bytes memory unwind =
            abi.encodeCall(MockRouter.unwind, (address(tokenIn), IN, address(weth), produce));
        bytes memory callbackData = bytes.concat(bytes1(0x01), bytes1(0x01), unwind);

        BexFillExecutorV3.FillPlan memory plan = BexFillExecutorV3.FillPlan({
            order: hex"01",
            sig: hex"02",
            callbackData: callbackData,
            minProfit: minProfit,
            builderShareBps: shareBps,
            recipient: RECIP,
            tag: bytes32(0),
            orderHash: bytes32(0)
        });
        bytes memory standard = abi.encodeCall(executor.execute, (plan));
        return bytes.concat(standard, abi.encode(requiredOut));
    }

    // ── baseline mechanics still hold ──

    function test_unwindDeliveringEnough_passesFloor() public {
        vm.fee(1); // 1 wei basefee — bar negligible, but profit must still distribute
        bytes memory cd = _buildCall(PRODUCE, 90 ether, 0, 5_000);
        uint256 cbBefore = CB.balance;
        uint256 recipBefore = RECIP.balance;
        (bool ok,) = address(executor).call(cd);
        assertTrue(ok);
        // margin 1 ether realised; share path tiny at this basefee so bar dominates — the
        // split is tested exactly in the bar/share tests below; here just conservation:
        assertEq(CB.balance - cbBefore + (RECIP.balance - recipBefore), MARGIN);
    }

    function test_unwindShortOfWiredRequirement_revertsEarly() public {
        vm.fee(1);
        bytes memory cd = _buildCall(80 ether, 90 ether, 0, 0);
        (bool ok, bytes memory ret) = address(executor).call(cd);
        assertFalse(ok);
        assertEq(bytes4(ret), UnwindBelowRequired.selector);
    }

    // ── payment-bar mechanics ──

    function test_lowBaseFee_shareDominates() public {
        // basefee 1 wei: bar is dust; share (50% of 1 ether) is what the coinbase gets
        vm.fee(1);
        bytes memory cd = _buildCall(PRODUCE, 90 ether, 0, 5_000);
        uint256 cbBefore = CB.balance;
        (bool ok,) = address(executor).call(cd);
        assertTrue(ok);
        assertEq(CB.balance - cbBefore, 0.5 ether);
    }

    function test_highBaseFee_barDominates() public {
        // basefee 1 gwei with zero share: every wei the coinbase receives IS the bar —
        // (gasUsed + 30k tail + 21k) * 1e9 * 1.1. Recipient must take the residue.
        vm.fee(1 gwei);
        bytes memory cd = _buildCall(PRODUCE, 90 ether, 0, 0);
        uint256 cbBefore = CB.balance;
        uint256 recipBefore = RECIP.balance;
        (bool ok,) = address(executor).call(cd);
        assertTrue(ok);
        uint256 paid = CB.balance - cbBefore;
        // bar is gas-dependent; bound it rather than pinning exact gas:
        // floor: even at zero gas used the tail+intrinsic alone give (30k+21k)*1e9*1.1
        assertGt(paid, 51_000 * 1 gwei);
        // ceiling: the whole execute is far under 1M gas, so payment must stay below that scale
        assertLt(paid, 1_000_000 * 1 gwei * 2);
        // recipient still took the residue and the books balance
        assertEq(paid + (RECIP.balance - recipBefore), MARGIN);
    }

    function test_extremeBaseFee_revertsInclusionBarUnpayable() public {
        // basefee 100 gwei: bar alone (~51k gas * 100 gwei * 1.1 ≈ 0.0056 ether minimum,
        // realistically much more) — set the share to zero and minProfit to the full margin,
        // then check the unpayable direction directly: with bar exceeding profit the fill
        // must revert rather than land un-includable. At 10_000 gwei the bar dwarfs 1 ether.
        vm.fee(10_000 gwei);
        bytes memory cd = _buildCall(PRODUCE, 90 ether, 0, 0);
        (bool ok, bytes memory ret) = address(executor).call(cd);
        assertFalse(ok);
        assertEq(bytes4(ret), InclusionBarUnpayable.selector);
        // nothing moved: coinbase and recipient untouched
        assertEq(CB.balance, 0);
        assertEq(RECIP.balance, 0);
    }

    function test_barStrictlyExceedsStrictFloor() public {
        // the inclusion relation is strict: pay MORE than (gas + 21k) x basefee.
        // coinbase receipt must exceed the receipt-independent floor by the margin.
        vm.fee(1 gwei);
        bytes memory cd = _buildCall(PRODUCE, 90 ether, 0, 0);
        uint256 cbBefore = CB.balance;
        (bool ok,) = address(executor).call(cd);
        assertTrue(ok);
        uint256 paid = CB.balance - cbBefore;
        // strict floor at zero measured-gas with margin: 51_000 * 1e9 * 1.1 = 56100 gwei
        assertGt(paid, 56_000 * 1 gwei);
    }

    function test_profitFloorStillEnforced() public {
        vm.fee(1);
        // minProfit above the realised margin must revert before any distribution
        bytes memory cd = _buildCall(PRODUCE, 90 ether, 2 ether, 5_000);
        (bool ok, bytes memory ret) = address(executor).call(cd);
        assertFalse(ok);
        assertEq(bytes4(ret), ProfitBelowPlan.selector);
    }
}
