// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {TimeLockMerkleDropH21} from "../src/TimeLockMerkleDropH21.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {WalletGas} from "./utils/WalletGas.sol";

/// @dev Make the receiver's work visible to WalletGas even if the vault emits its event before paying.
/// Two fresh storage writes cost more than 40,000 gas, so a fixed allowance on the payment would fail here.
contract SweepReceiver {
    uint256 public credited;
    address public payer;

    event Credited(address indexed from, uint256 amount, uint256 total);

    receive() external payable {
        credited += msg.value;
        payer = msg.sender;
        emit Credited(msg.sender, msg.value, credited);
    }
}

contract TimeLockMerkleDropH21LifecycleTest is DropFixture, WalletGas {
    function test_sweepAtWalletGasPaysAContractAtExpiry() public {
        SweepReceiver recipient = new SweepReceiver();
        address payable to = payable(address(recipient));
        vm.deal(address(shipped), 1 wei);
        vm.warp(EXPIRES_AT);

        assertSameAtWalletGas(OWNER, address(shipped), abi.encodeCall(shipped.sweepAfterExpiry, (to)));

        // The helper restores its snapshot. Check the actual payment as well as equality of the two runs.
        vm.expectEmit(address(recipient));
        emit SweepReceiver.Credited(address(shipped), 1 wei, 1 wei);
        vm.prank(OWNER);
        shipped.sweepAfterExpiry(to);
        assertEq(recipient.credited(), 1 wei);
        assertEq(recipient.payer(), address(shipped));
        assertEq(to.balance, 1 wei);
        assertEq(address(shipped).balance, 0);
    }

    function test_receiveAndClaimAtWalletGas() public {
        address caller = claimants[0];
        vm.deal(caller, 1 ether);
        vm.warp(UNLOCK_AT);
        assertSameAtWalletGas(caller, address(shipped), 1 ether, "");
        assertSameAtWalletGas(caller, address(drop), abi.encodeCall(drop.claim, (0, leaves[0], _proof(0))));
    }

    function test_fundedVaultRejectsValueOnSweepAndPreservesTheClaim() public {
        address payable recipient = payable(claimants[4]);
        bytes32[] memory proof = _proof(4);
        vm.warp(EXPIRES_AT - 1);
        vm.deal(address(drop), 1 ether);
        assertTrue(drop.verifyLeaf(leaves[4], proof));
        vm.prank(recipient);
        drop.claim(4, leaves[4], proof);
        assertEq(recipient.balance, 0);

        vm.expectRevert(TimeLockMerkleDropH21.NotYetExpired.selector);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);

        vm.warp(EXPIRES_AT);
        vm.deal(OWNER, 1 wei);
        vm.prank(OWNER);
        (bool ok,) = address(drop).call{value: 1 wei}(abi.encodeCall(drop.sweepAfterExpiry, (recipient)));
        assertFalse(ok, "payable sweep");
        assertEq(OWNER.balance, 1 wei);
        assertEq(address(drop).balance, 1 ether);

        vm.prank(OWNER);
        drop.sweepAfterExpiry(recipient);
        assertEq(recipient.balance, 1 ether);
        assertEq(address(drop).balance, 0);
        assertTrue(drop.verifyLeaf(leaves[4], proof));
        assertTrue(drop.isClaimed(4));
        _assertRecord(drop, 4, recipient, leaves[4], EXPIRES_AT - 1);
    }

    function test_ownerCannotMintApproveOrUpgradeWithCompleteCalldata() public {
        // Supply all arguments so the ABI decoder itself cannot be the reason for rejection.
        vm.warp(UNLOCK_AT);
        vm.startPrank(OWNER);
        (bool minted,) = address(shipped).call(abi.encodeWithSignature("mint(address,uint256)", claimants[0], 1));
        (bool approved,) = address(shipped).call(abi.encodeWithSignature("approve(address,uint256)", claimants[0], 1));
        (bool upgraded,) =
            address(shipped).call(abi.encodeWithSignature("upgradeToAndCall(address,bytes)", address(drop), bytes("")));
        vm.stopPrank();
        assertFalse(minted);
        assertFalse(approved);
        assertFalse(upgraded);
        assertEq(shipped.totalSupply(), 0);
        assertEq(shipped.MERKLE_ROOT(), REAL_ROOT);
    }

    /// @dev Identify the bitmap word through the getter, independent of the guard's storage layout.
    function _bitmapSlot(uint256 index) private returns (bytes32) {
        vm.record();
        drop.isClaimed(index);
        (bytes32[] memory reads,) = vm.accesses(address(drop));
        assertEq(reads.length, 1, "expected one bitmap word");
        return reads[0];
    }

    /// @dev Use the specified event ABI independently of the contract's event declaration.
    function _claimAndCheckLog(uint256 index, uint256 leafIndex, uint64 at) private {
        address caller = claimants[leafIndex];
        bytes32 leaf = leaves[leafIndex];
        bytes32[] memory proof = _proof(leafIndex);
        vm.recordLogs();
        vm.prank(caller, OWNER);
        drop.claim(index, leaf, proof);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].emitter, address(drop));
        assertEq(logs[0].topics.length, 4);
        assertEq(logs[0].topics[0], keccak256("DropClaimed(uint8,uint256,address,bytes32,uint64)"));
        assertEq(logs[0].topics[1], bytes32(uint256(21)));
        assertEq(logs[0].topics[2], bytes32(index));
        assertEq(logs[0].topics[3], bytes32(uint256(uint160(caller))));
        assertEq(logs[0].data, abi.encode(leaf, at));
        assertTrue(drop.isClaimed(index));
        _assertRecord(drop, index, caller, leaf, at);
    }

    /// @dev Two leaves claimed under any two indexes of one word, at the first and the last second of the window.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_packedClaimsAcrossTheWindow(uint248 word, uint8 bit) public {
        uint256 index = uint256(word) * 256 + bit;
        uint256 peer = index ^ 128; // Same word, opposite half.
        uint256 adjacent = index ^ 256; // Same bit, different word, even at uint256.max.
        bytes32 slot = _bitmapSlot(index);
        assertEq(_bitmapSlot(peer), slot);
        assertNotEq(_bitmapSlot(adjacent), slot);

        vm.warp(UNLOCK_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH21.NotYetUnlocked.selector);
        drop.claim(index, leaves[0], _proof(0));
        _assertUnclaimed(drop, index);

        vm.warp(UNLOCK_AT);
        _claimAndCheckLog(index, 0, UNLOCK_AT);
        uint256 mask = uint256(1) << bit;
        assertEq(uint256(vm.load(address(drop), slot)), mask);

        vm.warp(EXPIRES_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH21.InvalidProof.selector);
        drop.claim(peer, ~leaves[1], _proof(1));
        _assertUnclaimed(drop, peer);
        _claimAndCheckLog(peer, 1, EXPIRES_AT - 1);
        assertEq(uint256(vm.load(address(drop), slot)), mask | (uint256(1) << (bit ^ 128)));
        _assertUnclaimed(drop, adjacent);

        vm.expectRevert(TimeLockMerkleDropH21.AlreadyClaimed.selector);
        drop.claim(index, ~leaves[0], _emptyProof());
        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH21.DropExpired.selector);
        drop.claim(index, ~leaves[0], _emptyProof());
        _assertRecord(drop, index, claimants[0], leaves[0], UNLOCK_AT);
        _assertRecord(drop, peer, claimants[1], leaves[1], EXPIRES_AT - 1);
    }

    function test_lateDeploymentCannotReopenByTruncatingTime() public {
        // Narrowing the timestamp before checking the window would turn this back into UNLOCK_AT.
        vm.warp((uint256(1) << 64) + UNLOCK_AT);
        TimeLockMerkleDropH21 late = new TimeLockMerkleDropH21();
        assertFalse(late.isWindowOpen());
        vm.expectRevert(TimeLockMerkleDropH21.DropExpired.selector);
        late.claim(type(uint256).max, REAL_ROOT, _emptyProof());
        _assertUnclaimed(late, type(uint256).max);

        vm.deal(address(late), 1 wei);
        address payable to = payable(claimants[0]);
        vm.expectRevert(TimeLockMerkleDropH21.NotOwner.selector);
        vm.prank(to, OWNER);
        late.sweepAfterExpiry(to);
        vm.prank(OWNER, to);
        late.sweepAfterExpiry(to);
        assertEq(to.balance, 1 wei);
        assertEq(address(late).balance, 0);
    }
}
