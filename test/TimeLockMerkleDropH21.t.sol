// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH21} from "../src/TimeLockMerkleDropH21.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {MerkleTreeLib} from "./utils/MerkleTreeLib.sol";

/// @dev Stands in for the owner wallet being a contract that re-enters the sweep while it is paid.
contract ReentrantOwner {
    TimeLockMerkleDropH21 private target;
    bytes4 public innerError;
    bool public reentered;
    uint256 public received;

    function attack(TimeLockMerkleDropH21 target_) external {
        target = target_;
        target_.sweepAfterExpiry(payable(address(this)));
    }

    receive() external payable {
        received += msg.value;
        try target.sweepAfterExpiry(payable(address(this))) {
            reentered = true;
        } catch (bytes memory reason) {
            innerError = bytes4(reason);
        }
    }
}

/// @dev A recipient that cannot receive ETH.
contract RejectingRecipient {}

contract TimeLockMerkleDropH21Test is DropFixture {
    address internal stranger = makeAddr("stranger");
    address payable internal treasury = payable(makeAddr("treasury"));

    // ---------------------------------------------------------------------------------------------------------
    // Constants and metadata
    // ---------------------------------------------------------------------------------------------------------

    function test_constants() public view {
        assertEq(shipped.DROP_HOUR(), 21);
        assertEq(shipped.UNLOCK_AT(), 1798725600);
        assertEq(shipped.EXPIRES_AT(), 1798812000);
        assertEq(shipped.EXPIRES_AT() - shipped.UNLOCK_AT(), 86400, "window is exactly 24 hours");
        assertEq(shipped.MERKLE_ROOT(), 0xc1cdb32978d33508c15b2352167019219ef1c07ddf88d7553c666f1390daa47f);
        assertEq(shipped.OWNER(), 0x293a101C65A367263141E0F354f1c6fCD190CEf3);
    }

    function test_metadata() public view {
        assertEq(shipped.name(), "TimeLockMerkleDropH21");
        assertEq(shipped.symbol(), "TLMD21");
        assertEq(shipped.totalSupply(), 0);
        assertEq(shipped.owner(), OWNER);
    }

    function test_ownerIsNeverTheDeployer() public view {
        // This test contract deployed both instances.
        assertTrue(shipped.owner() != address(this));
        assertTrue(shipped.owner() != tx.origin);
        assertTrue(shipped.owner() != address(0));
    }

    function test_hasNoPauseUpgradeOrOwnershipFunctions() public {
        string[8] memory signatures = [
            "pause()",
            "unpause()",
            "transferOwnership(address)",
            "renounceOwnership()",
            "upgradeTo(address)",
            "upgradeToAndCall(address,bytes)",
            "mint(address,uint256)",
            "setMerkleRoot(bytes32)"
        ];
        for (uint256 i; i < signatures.length; ++i) {
            vm.prank(OWNER);
            (bool ok,) = address(shipped).call(abi.encodePacked(bytes4(keccak256(bytes(signatures[i]))), uint256(1)));
            assertFalse(ok, signatures[i]);
        }
    }

    // ---------------------------------------------------------------------------------------------------------
    // Window
    // ---------------------------------------------------------------------------------------------------------

    function test_isWindowOpen_boundaries() public {
        vm.warp(0);
        assertFalse(shipped.isWindowOpen());
        vm.warp(UNLOCK_AT - 1);
        assertFalse(shipped.isWindowOpen());
        vm.warp(UNLOCK_AT);
        assertTrue(shipped.isWindowOpen());
        vm.warp(EXPIRES_AT - 1);
        assertTrue(shipped.isWindowOpen());
        vm.warp(EXPIRES_AT);
        assertFalse(shipped.isWindowOpen());
        vm.warp(uint256(EXPIRES_AT) + 365 days);
        assertFalse(shipped.isWindowOpen());
    }

    // ---------------------------------------------------------------------------------------------------------
    // Claim: time boundaries
    // ---------------------------------------------------------------------------------------------------------

    function test_claim_revertsOneSecondBeforeUnlock() public {
        vm.warp(UNLOCK_AT - 1);
        bytes32[] memory proof = _proof(0);
        vm.expectRevert(TimeLockMerkleDropH21.NotYetUnlocked.selector);
        vm.prank(claimants[0]);
        drop.claim(0, leaves[0], proof);
        _assertUnclaimed(drop, 0);
    }

    function test_claim_revertsLongBeforeUnlock() public {
        vm.warp(1);
        bytes32[] memory proof = _proof(0);
        vm.expectRevert(TimeLockMerkleDropH21.NotYetUnlocked.selector);
        drop.claim(0, leaves[0], proof);
    }

    function test_claim_succeedsAtUnlock() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = _proof(3);

        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH21.DropClaimed(DROP_HOUR, 3, claimants[3], leaves[3], UNLOCK_AT);
        vm.prank(claimants[3]);
        drop.claim(3, leaves[3], proof);

        assertTrue(drop.isClaimed(3));
        _assertRecord(drop, 3, claimants[3], leaves[3], UNLOCK_AT);
    }

    function test_claim_succeedsOneSecondBeforeExpiry() public {
        vm.warp(EXPIRES_AT - 1);
        bytes32[] memory proof = _proof(6);

        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH21.DropClaimed(DROP_HOUR, 6, claimants[6], leaves[6], EXPIRES_AT - 1);
        vm.prank(claimants[6]);
        drop.claim(6, leaves[6], proof);

        assertTrue(drop.isClaimed(6));
        _assertRecord(drop, 6, claimants[6], leaves[6], EXPIRES_AT - 1);
    }

    function test_claim_revertsAtExpiry() public {
        vm.warp(EXPIRES_AT);
        bytes32[] memory proof = _proof(0);
        vm.expectRevert(TimeLockMerkleDropH21.DropExpired.selector);
        vm.prank(claimants[0]);
        drop.claim(0, leaves[0], proof);
        _assertUnclaimed(drop, 0);
    }

    function test_claim_revertsLongAfterExpiry() public {
        vm.warp(uint256(EXPIRES_AT) + 3650 days);
        bytes32[] memory proof = _proof(0);
        vm.expectRevert(TimeLockMerkleDropH21.DropExpired.selector);
        drop.claim(0, leaves[0], proof);
    }

    /// @dev The time gates on the unmodified bytecode. No real leaf is known, so inside the window the public root
    /// with an empty proof (which `verifyLeaf` accepts) must be refused as `InvalidProof`.
    function test_shipped_claimBoundaries() public {
        bytes32[] memory none = _emptyProof();
        assertTrue(shipped.verifyLeaf(REAL_ROOT, none));

        vm.warp(UNLOCK_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH21.NotYetUnlocked.selector);
        shipped.claim(0, REAL_ROOT, none);

        vm.warp(UNLOCK_AT);
        vm.expectRevert(TimeLockMerkleDropH21.InvalidProof.selector);
        shipped.claim(0, REAL_ROOT, none);

        vm.warp(EXPIRES_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH21.InvalidProof.selector);
        shipped.claim(0, REAL_ROOT, none);

        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH21.DropExpired.selector);
        shipped.claim(0, REAL_ROOT, none);
        _assertUnclaimed(shipped, 0);
    }

    /// @dev Regression for the index-squatting report: the public root with an empty proof cannot occupy indexes,
    /// and the real holder of an index can still claim it afterwards.
    function test_claim_rootWithEmptyProofCannotSquatIndexes() public {
        address squatter = makeAddr("squatter");
        vm.warp(UNLOCK_AT);
        vm.startPrank(squatter);
        for (uint256 i; i < 256; ++i) {
            vm.expectRevert(TimeLockMerkleDropH21.InvalidProof.selector);
            drop.claim(i, testRoot, _emptyProof());
            vm.expectRevert(TimeLockMerkleDropH21.InvalidProof.selector);
            shipped.claim(i, REAL_ROOT, _emptyProof());
        }
        vm.stopPrank();
        for (uint256 i; i < 256; ++i) {
            _assertUnclaimed(drop, i);
            _assertUnclaimed(shipped, i);
        }

        _claimAs(claimants[3], 3, 3);
        _assertRecord(drop, 3, claimants[3], leaves[3], UNLOCK_AT);
    }

    // ---------------------------------------------------------------------------------------------------------
    // Claim: duplicates and precedence
    // ---------------------------------------------------------------------------------------------------------

    function test_claim_duplicateReverts() public {
        vm.warp(UNLOCK_AT + 10);
        _claimAs(claimants[2], 2, 2);

        bytes32[] memory proof = _proof(2);
        vm.warp(UNLOCK_AT + 20);
        vm.expectRevert(TimeLockMerkleDropH21.AlreadyClaimed.selector);
        vm.prank(claimants[2]);
        drop.claim(2, leaves[2], proof);

        // The first record is untouched.
        _assertRecord(drop, 2, claimants[2], leaves[2], UNLOCK_AT + 10);
    }

    function test_claim_duplicateByAnotherCallerReverts() public {
        vm.warp(UNLOCK_AT);
        _claimAs(claimants[2], 2, 2);

        bytes32[] memory proof = _proof(2);
        vm.expectRevert(TimeLockMerkleDropH21.AlreadyClaimed.selector);
        vm.prank(stranger);
        drop.claim(2, leaves[2], proof);
        _assertRecord(drop, 2, claimants[2], leaves[2], UNLOCK_AT);
    }

    function test_claim_duplicateIndexWithAnotherValidLeafReverts() public {
        vm.warp(UNLOCK_AT);
        _claimAs(claimants[2], 2, 2);

        bytes32[] memory proof = _proof(5);
        vm.expectRevert(TimeLockMerkleDropH21.AlreadyClaimed.selector);
        vm.prank(claimants[5]);
        drop.claim(2, leaves[5], proof);
        _assertRecord(drop, 2, claimants[2], leaves[2], UNLOCK_AT);
    }

    function test_claim_alreadyClaimedIsReportedBeforeInvalidProof() public {
        vm.warp(UNLOCK_AT);
        _claimAs(claimants[1], 1, 1);

        bytes32[] memory bad = new bytes32[](1);
        bad[0] = bytes32(uint256(1));
        vm.expectRevert(TimeLockMerkleDropH21.AlreadyClaimed.selector);
        drop.claim(1, bytes32(uint256(2)), bad);
    }

    function test_claim_expiredIsReportedBeforeAlreadyClaimedAndInvalidProof() public {
        vm.warp(EXPIRES_AT - 1);
        _claimAs(claimants[1], 1, 1);

        vm.warp(EXPIRES_AT);
        bytes32[] memory proof = _proof(1);
        vm.expectRevert(TimeLockMerkleDropH21.DropExpired.selector);
        drop.claim(1, leaves[1], proof);

        bytes32[] memory bad = new bytes32[](1);
        vm.expectRevert(TimeLockMerkleDropH21.DropExpired.selector);
        drop.claim(9, bytes32(uint256(2)), bad);
    }

    function test_claim_notYetUnlockedIsReportedBeforeInvalidProof() public {
        vm.warp(UNLOCK_AT - 1);
        bytes32[] memory bad = new bytes32[](1);
        vm.expectRevert(TimeLockMerkleDropH21.NotYetUnlocked.selector);
        drop.claim(9, bytes32(uint256(2)), bad);
    }

    // ---------------------------------------------------------------------------------------------------------
    // Claim: proofs
    // ---------------------------------------------------------------------------------------------------------

    function test_claim_everyLeafOfTheTree() public {
        for (uint256 i; i < LEAF_COUNT; ++i) {
            vm.warp(UNLOCK_AT + i * 3600);
            assertFalse(drop.isClaimed(i));
            _claimAs(claimants[i], i, i);
            assertTrue(drop.isClaimed(i));
            _assertRecord(drop, i, claimants[i], leaves[i], uint64(UNLOCK_AT + i * 3600));
        }
        _assertUnclaimed(drop, LEAF_COUNT);
    }

    function test_claim_invalidProofReverts_wrongLeaf() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = _proof(0);
        vm.expectRevert(TimeLockMerkleDropH21.InvalidProof.selector);
        drop.claim(0, keccak256("not a leaf"), proof);
        _assertUnclaimed(drop, 0);
    }

    function test_claim_invalidProofReverts_proofOfAnotherLeaf() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = _proof(1);
        vm.expectRevert(TimeLockMerkleDropH21.InvalidProof.selector);
        drop.claim(0, leaves[0], proof);
        _assertUnclaimed(drop, 0);
    }

    function test_claim_invalidProofReverts_tamperedTruncatedExtendedAndEmpty() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory good = _proof(4);

        for (uint256 i; i < good.length; ++i) {
            bytes32[] memory tampered = _proof(4);
            tampered[i] = bytes32(uint256(tampered[i]) ^ 1);
            vm.expectRevert(TimeLockMerkleDropH21.InvalidProof.selector);
            drop.claim(4, leaves[4], tampered);
        }

        bytes32[] memory truncated = new bytes32[](good.length - 1);
        bytes32[] memory extended = new bytes32[](good.length + 1);
        for (uint256 i; i < good.length; ++i) {
            if (i < truncated.length) truncated[i] = good[i];
            extended[i] = good[i];
        }
        vm.expectRevert(TimeLockMerkleDropH21.InvalidProof.selector);
        drop.claim(4, leaves[4], truncated);
        vm.expectRevert(TimeLockMerkleDropH21.InvalidProof.selector);
        drop.claim(4, leaves[4], extended);
        vm.expectRevert(TimeLockMerkleDropH21.InvalidProof.selector);
        drop.claim(4, leaves[4], _emptyProof());

        _assertUnclaimed(drop, 4);
        // The index is still claimable with the right proof after the failed attempts.
        _claimAs(claimants[4], 4, 4);
        assertTrue(drop.isClaimed(4));
    }

    function test_shipped_claimInvalidProofReverts() public {
        vm.warp(UNLOCK_AT);
        vm.expectRevert(TimeLockMerkleDropH21.InvalidProof.selector);
        shipped.claim(0, leaves[0], _proof(0));
        vm.expectRevert(TimeLockMerkleDropH21.InvalidProof.selector);
        shipped.claim(0, bytes32(0), _emptyProof());
        _assertUnclaimed(shipped, 0);
    }

    function test_claim_bitmapWordBoundaries() public {
        vm.warp(UNLOCK_AT);
        uint256[6] memory indexes = [uint256(0), 255, 256, 511, 1 << 200, type(uint256).max];
        for (uint256 i; i < indexes.length; ++i) {
            assertFalse(drop.isClaimed(indexes[i]));
            _claimAs(claimants[i], indexes[i], i);
            assertTrue(drop.isClaimed(indexes[i]));
            _assertRecord(drop, indexes[i], claimants[i], leaves[i], UNLOCK_AT);
        }
        // Neighbours in the same and adjacent words are untouched.
        uint256[5] memory untouched = [uint256(1), 254, 257, 510, type(uint256).max - 1];
        for (uint256 i; i < untouched.length; ++i) {
            _assertUnclaimed(drop, untouched[i]);
        }
    }

    function test_claim_isNotPayable() public {
        vm.warp(UNLOCK_AT);
        vm.deal(claimants[0], 1 ether);
        bytes memory data = abi.encodeCall(TimeLockMerkleDropH21.claim, (0, leaves[0], _proof(0)));
        vm.prank(claimants[0]);
        (bool ok,) = address(drop).call{value: 1 wei}(data);
        assertFalse(ok);
        _assertUnclaimed(drop, 0);
        assertEq(address(drop).balance, 0);
    }

    function test_claim_movesNoValue() public {
        vm.deal(address(drop), 5 ether);
        vm.warp(UNLOCK_AT);
        _claimAs(claimants[0], 0, 0);
        assertEq(address(drop).balance, 5 ether);
        assertEq(claimants[0].balance, 0);
        assertEq(drop.totalSupply(), 0);
    }

    function test_claimRecord_unclaimedIsZero() public view {
        _assertUnclaimed(drop, 0);
        _assertUnclaimed(drop, type(uint256).max);
    }

    function test_verifyLeaf_ignoresTimeAndClaimState() public {
        vm.warp(1);
        assertTrue(drop.verifyLeaf(leaves[0], _proof(0)));
        assertFalse(drop.verifyLeaf(leaves[0], _proof(1)));
        assertFalse(shipped.verifyLeaf(leaves[0], _proof(0)));

        vm.warp(UNLOCK_AT);
        _claimAs(claimants[0], 0, 0);
        assertTrue(drop.verifyLeaf(leaves[0], _proof(0)));

        vm.warp(EXPIRES_AT + 1);
        assertTrue(drop.verifyLeaf(leaves[0], _proof(0)));
    }

    // ---------------------------------------------------------------------------------------------------------
    // Documented properties of the requested design (see README, "What a claim does and does not prove")
    // ---------------------------------------------------------------------------------------------------------

    /// @dev The contract cannot tie the caller to the leaf: whoever submits a valid leaf and proof is recorded.
    function test_documented_anyCallerHoldingAProofIsRecordedAsClaimant() public {
        vm.warp(UNLOCK_AT);
        _claimAs(stranger, 0, 0);
        _assertRecord(drop, 0, stranger, leaves[0], UNLOCK_AT);
    }

    /// @dev The contract cannot tie the index to the leaf: uniqueness is per index, not per leaf.
    function test_documented_oneLeafCanBeRecordedUnderSeveralIndexes() public {
        vm.warp(UNLOCK_AT);
        _claimAs(claimants[0], 0, 0);
        _claimAs(claimants[0], 100, 0);
        _assertRecord(drop, 0, claimants[0], leaves[0], UNLOCK_AT);
        _assertRecord(drop, 100, claimants[0], leaves[0], UNLOCK_AT);
    }

    /// @dev `MerkleProof.verify` accepts any node of the tree with the rest of its path, the root included.
    function test_documented_innerNodesAndTheRootVerifyAsLeaves() public {
        bytes32 inner = MerkleTreeLib.hashPair(leaves[0], leaves[1]);
        bytes32[] memory full = _proof(0);
        bytes32[] memory rest = new bytes32[](full.length - 1);
        for (uint256 i; i < rest.length; ++i) {
            rest[i] = full[i + 1];
        }
        assertTrue(drop.verifyLeaf(inner, rest));
        assertTrue(drop.verifyLeaf(testRoot, _emptyProof()));
        assertTrue(shipped.verifyLeaf(REAL_ROOT, _emptyProof()));

        vm.warp(UNLOCK_AT);
        vm.prank(stranger);
        drop.claim(77, inner, rest);
        _assertRecord(drop, 77, stranger, inner, UNLOCK_AT);
    }

    // ---------------------------------------------------------------------------------------------------------
    // Native ETH and sweepAfterExpiry
    // ---------------------------------------------------------------------------------------------------------

    function _fund(TimeLockMerkleDropH21 target, uint256 amount) internal {
        address funder = makeAddr("funder");
        vm.deal(funder, amount);
        vm.expectEmit(true, true, true, true, address(target));
        emit TimeLockMerkleDropH21.NativeReceived(funder, amount);
        vm.prank(funder);
        (bool ok,) = address(target).call{value: amount}("");
        assertTrue(ok, "funding failed");
    }

    function test_receive_acceptsEthAtAnyTime() public {
        vm.warp(1);
        _fund(shipped, 1 ether);
        vm.warp(UNLOCK_AT);
        _fund(shipped, 2 ether);
        vm.warp(EXPIRES_AT);
        _fund(shipped, 3 ether);
        assertEq(address(shipped).balance, 6 ether);
    }

    function test_unknownCallsRevert() public {
        (bool ok,) = address(shipped).call(hex"deadbeef");
        assertFalse(ok);
        (ok,) = address(shipped).call{value: 1}(hex"deadbeef");
        assertFalse(ok);
    }

    function test_sweep_revertsOneSecondBeforeExpiry() public {
        _fund(shipped, 1 ether);
        vm.warp(EXPIRES_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH21.NotYetExpired.selector);
        vm.prank(OWNER);
        shipped.sweepAfterExpiry(treasury);
        assertEq(address(shipped).balance, 1 ether);
    }

    function test_sweep_revertsBeforeUnlockAndDuringWindow() public {
        _fund(shipped, 1 ether);
        vm.warp(UNLOCK_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH21.NotYetExpired.selector);
        vm.prank(OWNER);
        shipped.sweepAfterExpiry(treasury);

        vm.warp(UNLOCK_AT);
        vm.expectRevert(TimeLockMerkleDropH21.NotYetExpired.selector);
        vm.prank(OWNER);
        shipped.sweepAfterExpiry(treasury);
        assertEq(address(shipped).balance, 1 ether);
    }

    function test_sweep_succeedsAtExpiry() public {
        _fund(shipped, 1.5 ether);
        vm.warp(EXPIRES_AT);

        vm.expectEmit(true, true, true, true, address(shipped));
        emit TimeLockMerkleDropH21.SweptAfterExpiry(treasury, 1.5 ether);
        vm.prank(OWNER);
        shipped.sweepAfterExpiry(treasury);

        assertEq(address(shipped).balance, 0);
        assertEq(treasury.balance, 1.5 ether);
    }

    function test_sweep_onlyOwner() public {
        _fund(shipped, 1 ether);

        // Before expiry and after it, a stranger is refused as a stranger.
        vm.warp(EXPIRES_AT - 1);
        vm.expectRevert(TimeLockMerkleDropH21.NotOwner.selector);
        vm.prank(stranger);
        shipped.sweepAfterExpiry(payable(stranger));

        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH21.NotOwner.selector);
        vm.prank(stranger);
        shipped.sweepAfterExpiry(payable(stranger));

        // Neither the deployer nor a claimant is the owner.
        vm.expectRevert(TimeLockMerkleDropH21.NotOwner.selector);
        shipped.sweepAfterExpiry(treasury);
        vm.expectRevert(TimeLockMerkleDropH21.NotOwner.selector);
        vm.prank(claimants[0]);
        shipped.sweepAfterExpiry(treasury);

        assertEq(address(shipped).balance, 1 ether);
    }

    function test_sweep_revertsForZeroRecipient() public {
        _fund(shipped, 1 ether);
        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH21.ZeroRecipient.selector);
        vm.prank(OWNER);
        shipped.sweepAfterExpiry(payable(address(0)));
        assertEq(address(shipped).balance, 1 ether);
    }

    function test_sweep_revertsForSelfRecipient() public {
        _fund(shipped, 1 ether);
        vm.warp(EXPIRES_AT);
        vm.recordLogs();
        vm.expectRevert(TimeLockMerkleDropH21.SelfRecipient.selector);
        vm.prank(OWNER);
        shipped.sweepAfterExpiry(payable(address(shipped)));
        assertEq(vm.getRecordedLogs().length, 0, "no sweep logged");
        assertEq(address(shipped).balance, 1 ether);
    }

    function test_sweep_revertsWhenEmpty() public {
        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropH21.NothingToSweep.selector);
        vm.prank(OWNER);
        shipped.sweepAfterExpiry(treasury);
    }

    function test_sweep_revertsWhenRecipientRefuses_thenAnotherRecipientWorks() public {
        _fund(shipped, 1 ether);
        vm.warp(EXPIRES_AT);
        address payable rejecting = payable(address(new RejectingRecipient()));

        vm.expectRevert(TimeLockMerkleDropH21.SweepFailed.selector);
        vm.prank(OWNER);
        shipped.sweepAfterExpiry(rejecting);
        assertEq(address(shipped).balance, 1 ether);

        vm.prank(OWNER);
        shipped.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 1 ether);
    }

    function test_sweep_canRunAgainWhenMoreEthArrives() public {
        _fund(shipped, 1 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        shipped.sweepAfterExpiry(treasury);

        vm.expectRevert(TimeLockMerkleDropH21.NothingToSweep.selector);
        vm.prank(OWNER);
        shipped.sweepAfterExpiry(treasury);

        vm.warp(uint256(EXPIRES_AT) + 30 days);
        _fund(shipped, 2 ether);
        vm.prank(OWNER);
        shipped.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 3 ether);
        assertEq(address(shipped).balance, 0);
    }

    function test_sweep_doesNotTouchClaims() public {
        vm.warp(UNLOCK_AT);
        _claimAs(claimants[0], 0, 0);
        _fund(drop, 1 ether);

        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(treasury);

        assertTrue(drop.isClaimed(0));
        _assertRecord(drop, 0, claimants[0], leaves[0], UNLOCK_AT);
    }

    function test_sweep_reentrancyIsBlocked() public {
        // Make the owner address a contract that calls the sweep again while it is being paid.
        vm.etch(OWNER, address(new ReentrantOwner()).code);
        ReentrantOwner reentrantOwner = ReentrantOwner(payable(OWNER));

        vm.deal(address(shipped), 4 ether);
        vm.warp(EXPIRES_AT);
        reentrantOwner.attack(shipped);

        assertFalse(reentrantOwner.reentered(), "re-entered the sweep");
        assertEq(reentrantOwner.innerError(), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(reentrantOwner.received(), 4 ether);
        assertEq(OWNER.balance, 4 ether);
        assertEq(address(shipped).balance, 0);
    }
}
