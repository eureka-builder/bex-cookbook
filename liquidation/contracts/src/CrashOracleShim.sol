// SPDX-License-Identifier: BSD-3-Clause-Clear
pragma solidity 0.8.26;

/// A demonstration instrument, never deployed: the runtime code of this contract is installed
/// over the real Aave oracle in a bex_simulate state override, which is how the recipe replays
/// a cascade against the live builder. It answers getAssetPrice with the crashed price for the
/// crash asset and one dollar flat for everything else (the majors the watch set carries are
/// stables; the distortion against 0.9999 is a hundredth of a cent on the dollar, and the
/// execute's profit does not depend on oracle prices at all - only the health accounting does).
/// The real conversion, the real seizure math, the real pool: everything that moves value in
/// the simulation is the chain's own state. Only the price print is theatre, and it is labelled
/// as such wherever the demo runs.
contract CrashOracleShim {
    address public immutable crashAsset;
    uint256 public immutable crashedPrice;

    constructor(address _crashAsset, uint256 _crashedPrice) {
        crashAsset = _crashAsset;
        crashedPrice = _crashedPrice;
    }

    fallback(bytes calldata data) external returns (bytes memory) {
        // getAssetPrice(address): selector plus one word; anything else prices at a dollar
        if (data.length >= 36) {
            address asset = address(uint160(uint256(bytes32(data[4:36]))));
            if (asset == crashAsset) {
                return abi.encode(crashedPrice);
            }
        }
        return abi.encode(uint256(1e8));
    }
}
