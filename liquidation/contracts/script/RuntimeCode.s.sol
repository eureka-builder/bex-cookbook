// SPDX-License-Identifier: BSD-3-Clause-Clear
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {LiquidationSolver} from "../src/LiquidationSolver.sol";
import {LiquidationExecutor} from "../src/LiquidationExecutor.sol";
import {CrashOracleShim} from "../src/CrashOracleShim.sol";

/// Writes the RUNTIME code of the constructed solver, executor and crash shim to
/// out-runtime/{solver,executor,crash-oracle}.hex. No broadcast: the contracts exist only in
/// the script's EVM, immutables filled. The hex is what the bot sends in the request's compute
/// code field, and what the demo installs over the executor address in state overrides - the
/// same extraction discipline the fill recipe verified byte-identical against mainnet.
///   forge script script/RuntimeCode.s.sol
contract RuntimeCode is Script {
    // mainnet canon, chain-verified during the forensic build
    address constant AAVE_POOL = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;
    address constant AAVE_ORACLE = 0x54586bE62E3c3580375aE3723C145253060Ca0C2;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC_VARIABLE_DEBT = 0x72E95b8931767C79bA4EeE721354d6E99a61D004;

    function run() external {
        _write(
            "solver",
            address(
                new LiquidationSolver(
                    AAVE_POOL, AAVE_ORACLE, WETH, USDC_VARIABLE_DEBT, 0x4d5F47FA6A74757f35C14fD3a6Ef8E3C9BC514E8
                )
            )
            .code
        );
        _write("executor", address(new LiquidationExecutor(AAVE_POOL, WETH)).code);
        // the shim is parameterized by crash depth per run: CRASH_PRICE env, 8dp USD per WETH,
        // default 40% off a 1450 print - the shape of the forensic month's cascade candles
        uint256 crashPrice = vm.envOr("CRASH_PRICE", uint256(87_000_000_000));
        _write("crash-oracle", address(new CrashOracleShim(WETH, crashPrice)).code);
    }

    function _write(string memory name, bytes memory code) internal {
        string memory path = string.concat("out-runtime/", name, ".hex");
        vm.createDir("out-runtime", true);
        vm.writeFile(path, vm.toString(code));
        console.log("%s: %s bytes, keccak %s", path, code.length, vm.toString(keccak256(code)));
    }
}
