// SPDX-License-Identifier: BSD-3-Clause-Clear
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {ClaimsSolver} from "../src/ClaimsSolver.sol";
import {ClaimsExecutor} from "../src/ClaimsExecutor.sol";

/// Writes the RUNTIME code of the constructed solver and executor to
/// out-runtime/{solver,executor}.hex. No broadcast: the contracts exist only in the
/// script's EVM, immutables filled. The hex is what the bot sends in the request's compute
/// code field — the same extraction discipline the fill and liquidation recipes verified
/// byte-identical against mainnet.
///   forge script script/RuntimeCode.s.sol
contract RuntimeCode is Script {
    // mainnet canon, verified against the deployed SplitMain while reverse-engineering it
    address constant SPLIT_MAIN = 0x2ed6c4B5dA6378c7897AC67Ba9e43102Feb694EE;

    function run() external {
        _write("solver", address(new ClaimsSolver(SPLIT_MAIN)).code);
        _write("executor", address(new ClaimsExecutor(SPLIT_MAIN)).code);
    }

    function _write(string memory name, bytes memory code) internal {
        string memory path = string.concat("out-runtime/", name, ".hex");
        vm.createDir("out-runtime", true);
        vm.writeFile(path, vm.toString(code));
        console.log("%s: %s bytes, keccak %s", path, code.length, vm.toString(keccak256(code)));
    }
}
