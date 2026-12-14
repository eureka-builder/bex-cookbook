// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {FillSolverV2} from "../src/FillSolverV2.sol";
import {BexFillExecutorV3} from "../src/BexFillExecutorV3.sol";

/// Writes the RUNTIME code of the compute solver and the executor to out-runtime/*.hex.
/// No broadcast: the contracts exist only in the script's EVM. The solver is stateless, so
/// solver-v2.hex is universal. The executor's runtime embeds its constructor immutables, so
/// executor-v3.hex depends on the deployment parameters — pass the mainnet values or your own:
///
///   REACTOR=0x00000011F84B9aa48e5f8aA8B9897600006289Be \
///   TYCHO_ROUTER=0xe41c726421007e133a59365432fE886a73B45126 \
///   WETH=0xc02aaa39b223fe8d0a0e5c4f27ead9083c756cc2 \
///   forge script script/RuntimeCode.s.sol
///
/// (the defaults are the Ethereum mainnet deployment). The builder runs the solver at a fresh
/// empty target per request, so the solver is never deployed — only its code matters. The
/// executor hex is provided for verification of a deployed contract's runtime code.
contract RuntimeCode is Script {
    function run() external {
        _write("solver-v2", address(new FillSolverV2()).code);

        address reactor = vm.envOr("REACTOR", address(0x00000011F84B9aa48e5f8aA8B9897600006289Be));
        address router = vm.envOr("TYCHO_ROUTER", address(0xe41c726421007e133a59365432fE886a73B45126));
        address weth = vm.envOr("WETH", address(0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2));
        _write("executor-v3", address(new BexFillExecutorV3(reactor, router, weth)).code);
    }

    function _write(string memory name, bytes memory code) internal {
        string memory path = string.concat("out-runtime/", name, ".hex");
        vm.createDir("out-runtime", true);
        vm.writeFile(path, vm.toString(code));
        console.log("%s: %s bytes, keccak %s", path, code.length, vm.toString(keccak256(code)));
    }
}
