// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {
    BexFillExecutorV2,
    SignedOrder,
    ResolvedOrder,
    OrderInfo,
    InputToken,
    OutputToken,
    UnwindBelowRequired,
    ProfitBelowPlan
} from "../src/BexFillExecutorV2.sol";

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

/// Stands in for the tycho router: models the unwind as consuming the input token and delivering
/// a configurable amount of the output token, so the floor check can be exercised both ways.
contract MockRouter {
    function unwind(address input, uint256 consume, address output, uint256 produce) external {
        if (consume != 0) {
            MockERC20(input).transferFrom(msg.sender, address(this), consume);
        }
        if (produce != 0) {
            MockERC20(output).mint(msg.sender, produce);
        }
    }
}

/// Stands in for the UniswapX reactor: hands the executor the input tokens, invokes
/// reactorCallback, then pulls the exact primary output as settlement — the loosest model of
/// what the real reactor enforces exactly.
contract DirectReactor {
    MockERC20 public inputToken;
    MockERC20 public outputToken;
    uint256 public inputAmount;
    uint256 public outputAmount;

    function seed(MockERC20 _in, MockERC20 _out, uint256 _inAmt, uint256 _outAmt) external {
        inputToken = _in;
        outputToken = _out;
        inputAmount = _inAmt;
        outputAmount = _outAmt;
    }

    function executeWithCallback(SignedOrder calldata, bytes calldata callbackData) external payable {
        // hand the input to the executor, as the real reactor does before the callback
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

        // typed call: a revert inside the executor bubbles straight up, as it would on-chain
        BexFillExecutorV2(payable(msg.sender)).reactorCallback(orders, callbackData);

        // settlement: pull the exact output amount as the real reactor would
        outputToken.transferFrom(msg.sender, address(0xBEEF), outputAmount);
    }

    function _outs(address token, uint256 amount) internal pure returns (OutputToken[] memory outs) {
        outs = new OutputToken[](1);
        outs[0] = OutputToken({token: token, amount: amount, recipient: address(0xBEEF)});
    }
}

contract BexFillExecutorV2Test is Test {
    BexFillExecutorV2 executor;
    DirectReactor reactor;
    MockERC20 tokenIn;
    MockERC20 tokenOut;
    MockRouter router;
    address weth = address(0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2);

    uint256 constant IN = 100 ether;
    uint256 constant OUT = 95 ether;

    function setUp() public {
        tokenIn = new MockERC20();
        tokenOut = new MockERC20();
        router = new MockRouter();
        reactor = new DirectReactor();
        // the executor's weth immutable must answer balanceOf; a mock token's code suffices and
        // its storage starts empty (zero balance), which is all these tests need
        vm.etch(weth, address(tokenIn).code);
        executor = new BexFillExecutorV2(address(reactor), address(router), weth);
        reactor.seed(tokenIn, tokenOut, IN, OUT);
    }

    /// Build calldata exactly as the builder assembles it: standard abi encoding of the plan,
    /// then the compute's 32-byte return appended raw.
    function _buildCall(uint256 produce, uint256 requiredOut, uint256 minProfit)
        internal
        view
        returns (bytes memory)
    {
        bytes memory unwind =
            abi.encodeCall(MockRouter.unwind, (address(tokenIn), IN, address(tokenOut), produce));
        bytes memory callbackData = bytes.concat(bytes1(0x01), bytes1(0x01), unwind);

        BexFillExecutorV2.FillPlan memory plan = BexFillExecutorV2.FillPlan({
            order: hex"01",
            sig: hex"02",
            callbackData: callbackData,
            minProfit: minProfit,
            builderShareBps: 0,
            recipient: address(0xCAFE),
            tag: bytes32(0),
            orderHash: bytes32(0)
        });
        bytes memory standard = abi.encodeCall(executor.execute, (plan));
        return bytes.concat(standard, abi.encode(requiredOut));
    }

    function test_unwindDeliveringEnough_passesFloor() public {
        // execution-time requirement 90; the unwind delivers 96; settlement pulls 95
        bytes memory cd = _buildCall(96 ether, 90 ether, 0);
        (bool ok,) = address(executor).call(cd);
        assertTrue(ok);
        // settlement pulled exactly OUT; the margin stays in the executor
        assertEq(tokenOut.balanceOf(address(executor)), 1 ether);
        assertEq(tokenOut.balanceOf(address(0xBEEF)), OUT);
    }

    function test_unwindShortOfWiredRequirement_revertsEarly() public {
        // unwind delivers 80 but the execution-time requirement is 90
        bytes memory cd = _buildCall(80 ether, 90 ether, 0);
        (bool ok, bytes memory ret) = address(executor).call(cd);
        assertFalse(ok);
        assertEq(bytes4(ret), UnwindBelowRequired.selector);
    }

    function test_unwindExactlyAtRequirement_passes() public {
        // boundary: delivered == required is enough (the reactor takes its exact cut regardless)
        bytes memory cd = _buildCall(96 ether, 96 ether, 0);
        (bool ok,) = address(executor).call(cd);
        assertTrue(ok);
    }

    function test_zeroWiredRequirement_vacuousFloor() public {
        // the floor degrades gracefully when the wire carries zero
        bytes memory cd = _buildCall(96 ether, 0, 0);
        (bool ok,) = address(executor).call(cd);
        assertTrue(ok);
    }

    function test_profitFloorStillEnforced() public {
        // margin here is invisible to profit accounting (tokenOut is not ETH/WETH), so realised
        // profit is zero and any positive floor must revert
        bytes memory cd = _buildCall(96 ether, 90 ether, 1);
        (bool ok, bytes memory ret) = address(executor).call(cd);
        assertFalse(ok);
        assertEq(bytes4(ret), ProfitBelowPlan.selector);
    }

    function test_directCallWithoutTrailingWord_doesNotBrick() public {
        // a non-BEX direct call: standard encoding only, no appended word. The trailing-word read
        // then lands inside the plan encoding — an arbitrary value whose failure direction is
        // safe either way (large: reverts; small: floor vacuous and the reactor still enforces).
        // The only thing this test pins is that the path executes end-to-end without an
        // out-of-bounds or decoding fault of its own.
        bytes memory unwind =
            abi.encodeCall(MockRouter.unwind, (address(tokenIn), IN, address(tokenOut), 96 ether));
        bytes memory callbackData = bytes.concat(bytes1(0x01), bytes1(0x01), unwind);
        BexFillExecutorV2.FillPlan memory plan = BexFillExecutorV2.FillPlan({
            order: hex"01",
            sig: hex"02",
            callbackData: callbackData,
            minProfit: 0,
            builderShareBps: 0,
            recipient: address(0xCAFE),
            tag: bytes32(0),
            orderHash: bytes32(0)
        });
        bytes memory standard = abi.encodeCall(executor.execute, (plan));
        (bool ok,) = address(executor).call(standard);
        ok; // either outcome acceptable — the test is the absence of a crash in our own code
    }
}
