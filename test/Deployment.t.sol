// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {TimeLockMerkleDropH21} from "../src/TimeLockMerkleDropH21.sol";

/// @dev Deploys init code with CREATE2, as the launch factory does.
contract Create2Deployer {
    function deploy(bytes memory code, bytes32 salt) external returns (address created) {
        assembly ("memory-safe") {
            created := create2(0, add(code, 32), mload(code), salt)
        }
        require(created != address(0) && created.code.length > 0, "constructor failed");
    }
}

/// @notice Local rehearsal of what the launch checks: the contract deploys from its creation code alone, on an
/// empty chain, at any time, and its owner is the launch owner rather than whoever deployed it.
contract DeploymentTest is Test {
    address internal constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    function test_creationCodeTakesNoConstructorArguments() public {
        Create2Deployer factory = new Create2Deployer();
        bytes memory code = type(TimeLockMerkleDropH21).creationCode;
        TimeLockMerkleDropH21 drop = TimeLockMerkleDropH21(payable(factory.deploy(code, keccak256("h21"))));

        assertEq(drop.symbol(), "TLMD21");
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.DROP_HOUR(), 21);
        assertEq(drop.owner(), OWNER);
        assertTrue(drop.owner() != address(factory));
        assertTrue(drop.owner() != address(this));
        assertTrue(drop.owner() != tx.origin);
        assertEq(address(drop).balance, 0);
    }

    function test_deploysBeforeDuringAndAfterTheWindow() public {
        Create2Deployer factory = new Create2Deployer();
        bytes memory code = type(TimeLockMerkleDropH21).creationCode;
        uint256[5] memory times = [uint256(0), 1798725599, 1798725600, 1798812000, type(uint64).max];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            address created = factory.deploy(code, bytes32(i));
            assertGt(created.code.length, 0);
        }
    }

    function test_scriptDeployFunction() public {
        Deploy script = new Deploy();
        TimeLockMerkleDropH21 drop = script.deploy();
        assertEq(drop.symbol(), "TLMD21");
        assertEq(drop.owner(), OWNER);
        assertTrue(drop.owner() != address(script));
    }

    /// @dev Same scan as the launch's protected floor: within EIP-170 and no reachable DELEGATECALL, CALLCODE or
    /// SELFDESTRUCT.
    function test_runtimeIsBoundedAndHasNoEscapeOpcodes() public {
        bytes memory code = address(new TimeLockMerkleDropH21()).code;
        assertGt(code.length, 0);
        assertLe(code.length, 24_576);
        bool reachable = true;
        for (uint256 j; j < code.length; ++j) {
            uint8 op = uint8(code[j]);
            if (op == 0x5b) reachable = true;
            if (op >= 0x60 && op <= 0x7f) {
                j += op - 0x5f;
                continue;
            }
            if (reachable) assertTrue(op != 0xf4 && op != 0xf2 && op != 0xff, "forbidden opcode");
            if (op == 0x00 || op == 0x56 || op == 0xf3 || op == 0xfd || op == 0xfe || op == 0xff) reachable = false;
        }
    }
}
