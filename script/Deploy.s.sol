// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Script} from "forge-std/Script.sol";
import {TimeLockMerkleDropH21} from "../src/TimeLockMerkleDropH21.sol";

/// @notice Rehearsal script only. The IMD launch deploys the contract from its bytecode through the project
/// factory; nobody needs to run this. The contract takes no constructor arguments and has no configuration, so
/// the script reads no environment and does not depend on who calls it.
contract Deploy is Script {
    function run() external returns (TimeLockMerkleDropH21 drop) {
        vm.startBroadcast();
        drop = deploy();
        vm.stopBroadcast();
    }

    /// @notice Deploys the drop. Split out so tests can call it directly.
    function deploy() public returns (TimeLockMerkleDropH21 drop) {
        drop = new TimeLockMerkleDropH21();
    }
}
