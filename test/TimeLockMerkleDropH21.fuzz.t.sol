// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {TimeLockMerkleDropH21} from "../src/TimeLockMerkleDropH21.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {MerkleTreeLib} from "./utils/MerkleTreeLib.sol";

contract TimeLockMerkleDropH21FuzzTest is DropFixture {
    function testFuzz_constructorNeverRevertsOnTimestamp(uint256 timestamp) public {
        vm.warp(timestamp);
        TimeLockMerkleDropH21 fresh = new TimeLockMerkleDropH21();
        assertEq(fresh.symbol(), "TLMD21");
        assertEq(fresh.totalSupply(), 0);
        assertEq(fresh.owner(), OWNER);
        assertEq(fresh.isWindowOpen(), timestamp >= UNLOCK_AT && timestamp < EXPIRES_AT);
    }

    function testFuzz_isWindowOpen(uint256 timestamp) public {
        vm.warp(timestamp);
        assertEq(shipped.isWindowOpen(), timestamp >= UNLOCK_AT && timestamp < EXPIRES_AT);
    }

    function testFuzz_claim_revertsBeforeUnlock(uint256 timestamp, uint256 index, uint256 leafSeed, address caller)
        public
    {
        timestamp = bound(timestamp, 0, UNLOCK_AT - 1);
        uint256 leafIndex = leafSeed % LEAF_COUNT;
        bytes32[] memory proof = _proof(leafIndex);

        vm.warp(timestamp);
        vm.expectRevert(TimeLockMerkleDropH21.NotYetUnlocked.selector);
        vm.prank(caller);
        drop.claim(index, leaves[leafIndex], proof);
        _assertUnclaimed(drop, index);
    }

    function testFuzz_claim_revertsAtOrAfterExpiry(uint256 timestamp, uint256 index, uint256 leafSeed, address caller)
        public
    {
        timestamp = bound(timestamp, EXPIRES_AT, type(uint256).max);
        uint256 leafIndex = leafSeed % LEAF_COUNT;
        bytes32[] memory proof = _proof(leafIndex);

        vm.warp(timestamp);
        vm.expectRevert(TimeLockMerkleDropH21.DropExpired.selector);
        vm.prank(caller);
        drop.claim(index, leaves[leafIndex], proof);
        _assertUnclaimed(drop, index);
    }

    function testFuzz_claim_succeedsInsideWindow(uint256 timestamp, uint256 index, uint256 leafSeed, address caller)
        public
    {
        timestamp = bound(timestamp, UNLOCK_AT, EXPIRES_AT - 1);
        uint256 leafIndex = leafSeed % LEAF_COUNT;
        bytes32[] memory proof = _proof(leafIndex);

        vm.warp(timestamp);
        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH21.DropClaimed(DROP_HOUR, index, caller, leaves[leafIndex], uint64(timestamp));
        vm.prank(caller);
        drop.claim(index, leaves[leafIndex], proof);

        assertTrue(drop.isClaimed(index));
        _assertRecord(drop, index, caller, leaves[leafIndex], uint64(timestamp));
        assertEq(address(drop).balance, 0);
    }

    function testFuzz_claim_duplicateReverts(
        uint256 first,
        uint256 second,
        uint256 index,
        uint256 leafSeed,
        uint256 otherLeafSeed,
        address caller,
        address otherCaller
    ) public {
        first = bound(first, UNLOCK_AT, EXPIRES_AT - 1);
        second = bound(second, first, EXPIRES_AT - 1);
        uint256 leafIndex = leafSeed % LEAF_COUNT;
        uint256 otherLeafIndex = otherLeafSeed % LEAF_COUNT;

        vm.warp(first);
        _claimAs(caller, index, leafIndex);

        bytes32[] memory proof = _proof(otherLeafIndex);
        vm.warp(second);
        vm.expectRevert(TimeLockMerkleDropH21.AlreadyClaimed.selector);
        vm.prank(otherCaller);
        drop.claim(index, leaves[otherLeafIndex], proof);

        _assertRecord(drop, index, caller, leaves[leafIndex], uint64(first));
    }

    function testFuzz_claim_indexesAreIndependent(uint256 indexA, uint256 indexB, uint256 leafSeed) public {
        vm.assume(indexA != indexB);
        uint256 leafIndex = leafSeed % LEAF_COUNT;

        vm.warp(UNLOCK_AT);
        _claimAs(claimants[0], indexA, leafIndex);
        assertTrue(drop.isClaimed(indexA));
        _assertUnclaimed(drop, indexB);

        vm.warp(UNLOCK_AT + 1);
        _claimAs(claimants[1], indexB, (leafIndex + 1) % LEAF_COUNT);
        _assertRecord(drop, indexA, claimants[0], leaves[leafIndex], UNLOCK_AT);
        _assertRecord(drop, indexB, claimants[1], leaves[(leafIndex + 1) % LEAF_COUNT], UNLOCK_AT + 1);
    }

    function testFuzz_claim_invalidProofReverts(uint256 timestamp, uint256 index, bytes32 leaf, bytes32[] memory proof)
        public
    {
        vm.assume(!MerkleProof.verify(proof, testRoot, leaf));
        timestamp = bound(timestamp, UNLOCK_AT, EXPIRES_AT - 1);

        vm.warp(timestamp);
        assertFalse(drop.verifyLeaf(leaf, proof));
        vm.expectRevert(TimeLockMerkleDropH21.InvalidProof.selector);
        drop.claim(index, leaf, proof);
        _assertUnclaimed(drop, index);
    }

    function testFuzz_claim_tamperedProofReverts(uint256 leafSeed, uint256 position, uint256 flip) public {
        uint256 leafIndex = leafSeed % LEAF_COUNT;
        bytes32[] memory proof = _proof(leafIndex);
        position = position % proof.length;
        flip = bound(flip, 1, type(uint256).max);
        proof[position] = bytes32(uint256(proof[position]) ^ flip);

        vm.warp(UNLOCK_AT);
        vm.expectRevert(TimeLockMerkleDropH21.InvalidProof.selector);
        drop.claim(leafIndex, leaves[leafIndex], proof);
        _assertUnclaimed(drop, leafIndex);
    }

    function testFuzz_shipped_claimWithRealRoot(uint256 timestamp, uint256 index, bytes32 leaf, bytes32[] memory proof)
        public
    {
        // Nothing the fuzzer can produce is accepted against the real root: it has no preimage for it, and the one
        // trivially verifying pair (the root with an empty proof) is refused by `claim`.
        if (proof.length == 0 && index % 2 == 0) leaf = REAL_ROOT;
        timestamp = bound(timestamp, UNLOCK_AT, EXPIRES_AT - 1);
        vm.warp(timestamp);
        assertEq(shipped.verifyLeaf(leaf, proof), leaf == REAL_ROOT && proof.length == 0);
        vm.expectRevert(TimeLockMerkleDropH21.InvalidProof.selector);
        shipped.claim(index, leaf, proof);
        _assertUnclaimed(shipped, index);
    }

    /// @dev Trees of any size up to 33 leaves: every leaf verifies and can be claimed against its own root.
    function testFuzz_verifyLeaf_matchesIndependentTree(bytes32 seed, uint256 size, uint256 pick) public view {
        size = bound(size, 1, 33);
        pick = pick % size;
        bytes32[] memory tree = new bytes32[](size);
        for (uint256 i; i < size; ++i) {
            tree[i] = keccak256(abi.encode(seed, i));
        }
        bytes32 root = MerkleTreeLib.root(tree);
        bytes32[] memory proof = MerkleTreeLib.proof(tree, pick);

        assertTrue(MerkleProof.verify(proof, root, tree[pick]));
        // The contract answers for its own root only.
        assertEq(drop.verifyLeaf(tree[pick], proof), root == testRoot);
        assertEq(shipped.verifyLeaf(tree[pick], proof), root == REAL_ROOT);
    }

    function testFuzz_sweep_gating(uint256 timestamp, uint256 amount, uint256 recipientKey, address caller) public {
        amount = bound(amount, 1, 1_000_000 ether);
        address payable recipient = payable(vm.addr(bound(recipientKey, 1, type(uint128).max)));
        vm.assume(recipient.balance == 0);
        vm.deal(address(shipped), amount);
        vm.warp(timestamp);

        if (caller != OWNER) {
            vm.expectRevert(TimeLockMerkleDropH21.NotOwner.selector);
            vm.prank(caller);
            shipped.sweepAfterExpiry(recipient);
            assertEq(address(shipped).balance, amount);
        }

        if (timestamp < EXPIRES_AT) {
            vm.expectRevert(TimeLockMerkleDropH21.NotYetExpired.selector);
            vm.prank(OWNER);
            shipped.sweepAfterExpiry(recipient);
            assertEq(address(shipped).balance, amount);
            assertEq(recipient.balance, 0);
        } else {
            vm.prank(OWNER);
            shipped.sweepAfterExpiry(recipient);
            assertEq(address(shipped).balance, 0);
            assertEq(recipient.balance, amount);
        }
    }

    function testFuzz_sweep_beforeExpiryAlwaysReverts(uint256 timestamp, uint256 amount) public {
        timestamp = bound(timestamp, 0, EXPIRES_AT - 1);
        amount = bound(amount, 0, 1_000_000 ether);
        vm.deal(address(shipped), amount);
        vm.warp(timestamp);
        vm.expectRevert(TimeLockMerkleDropH21.NotYetExpired.selector);
        vm.prank(OWNER);
        shipped.sweepAfterExpiry(payable(OWNER));
        assertEq(address(shipped).balance, amount);
    }

    /// @dev An empty proof never records a claim, whatever the leaf, index, caller or time inside the window.
    function testFuzz_claim_emptyProofAlwaysReverts(uint256 timestamp, uint256 index, bytes32 leaf, address caller)
        public
    {
        if (uint256(leaf) % 3 == 0) leaf = testRoot;
        vm.warp(bound(timestamp, UNLOCK_AT, EXPIRES_AT - 1));
        vm.expectRevert(TimeLockMerkleDropH21.InvalidProof.selector);
        vm.prank(caller);
        drop.claim(index, leaf, new bytes32[](0));
        _assertUnclaimed(drop, index);
    }
}
