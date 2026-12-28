// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH21} from "../src/TimeLockMerkleDropH21.sol";
import {DropFixture} from "./utils/DropFixture.sol";

/// @dev Model the vault with the test root installed by the fixture, so there is a real leaf to claim. Predict
/// payments and the first claim from the inputs, so a valid call that unexpectedly reverts cannot disappear from
/// the accounting.
contract H21CustodyHandler is Test {
    TimeLockMerkleDropH21 private immutable vault;
    address private immutable owner;
    bytes32 private immutable root;
    uint64 private immutable unlock;
    uint64 private immutable expiry;
    bytes32 private immutable leaf;
    bytes32[] private proof;

    address payable[2] public actors;
    uint256[2] public expectedPayout;
    uint256 public funded;
    address public claimant;
    uint64 public claimedAt;
    bool public unexpectedSuccess;
    bool public unexpectedRevert;

    constructor(TimeLockMerkleDropH21 target, bytes32 leaf_, bytes32[] memory proof_) {
        vault = target;
        owner = target.owner();
        root = target.MERKLE_ROOT();
        unlock = target.UNLOCK_AT();
        expiry = target.EXPIRES_AT();
        leaf = leaf_;
        proof = proof_;
        actors[0] = payable(makeAddr("first recipient"));
        actors[1] = payable(makeAddr("second recipient"));
    }

    function advance(uint32 later) external {
        // Visit both sides of each boundary before exploring repeated funding and sweeps.
        if (block.timestamp < unlock) vm.warp(unlock);
        else if (block.timestamp < expiry - 1) vm.warp(expiry - 1);
        else if (block.timestamp < expiry) vm.warp(expiry);
        else vm.warp(block.timestamp + later);
    }

    function fund(uint96 seed, bool withoutCallback) external {
        uint256 amount = bound(seed, 0, 10 ether);
        funded += amount;
        if (withoutCallback) {
            // Simulate ETH credited without running receive(), e.g. a block reward.
            vm.deal(address(vault), address(vault).balance + amount);
        } else {
            vm.deal(address(this), amount);
            (bool ok,) = address(vault).call{value: amount}("");
            if (!ok) unexpectedRevert = true;
        }
    }

    function outstanding() public view returns (uint256) {
        return funded - expectedPayout[0] - expectedPayout[1];
    }

    function sweep(bool asOwner, uint8 destination) external {
        uint256 i = destination % 5;
        // The handler has no payable receive function, so it models a refusing recipient.
        address payable to = i < 2 ? actors[i] : payable(i == 2 ? address(this) : i == 3 ? address(0) : address(vault));
        bytes4 expectedError;
        if (!asOwner) expectedError = TimeLockMerkleDropH21.NotOwner.selector;
        else if (block.timestamp < expiry) expectedError = TimeLockMerkleDropH21.NotYetExpired.selector;
        else if (to == address(0)) expectedError = TimeLockMerkleDropH21.ZeroRecipient.selector;
        else if (to == address(vault)) expectedError = TimeLockMerkleDropH21.SelfRecipient.selector;
        else if (outstanding() == 0) expectedError = TimeLockMerkleDropH21.NothingToSweep.selector;
        else if (to == address(this)) expectedError = TimeLockMerkleDropH21.SweepFailed.selector;
        else expectedPayout[i] += outstanding();

        vm.prank(asOwner ? owner : actors[0]);
        (bool ok, bytes memory result) = address(vault).call(abi.encodeCall(vault.sweepAfterExpiry, (to)));
        _checkOutcome(ok, result, expectedError);
    }

    function claim(bool secondActor, uint8 submission) external {
        // Contend for a single index. Only the first valid in-window submission may change the record.
        address caller = actors[secondActor ? 1 : 0];
        uint256 kind = submission % 3;
        bytes32 submitted = leaf;
        bytes32[] memory path = proof;
        if (kind == 1) {
            submitted = ~leaf;
        } else if (kind == 2) {
            // The public root verifies with an empty path, but nobody holds it as a leaf.
            submitted = root;
            path = new bytes32[](0);
        }
        bytes4 expectedError;
        if (block.timestamp < unlock) {
            expectedError = TimeLockMerkleDropH21.NotYetUnlocked.selector;
        } else if (block.timestamp >= expiry) {
            expectedError = TimeLockMerkleDropH21.DropExpired.selector;
        } else if (claimedAt != 0) {
            expectedError = TimeLockMerkleDropH21.AlreadyClaimed.selector;
        } else if (kind != 0) {
            expectedError = TimeLockMerkleDropH21.InvalidProof.selector;
        } else {
            claimant = caller;
            claimedAt = uint64(block.timestamp);
        }

        vm.prank(caller);
        (bool ok, bytes memory result) =
            address(vault).call(abi.encodeCall(vault.claim, (type(uint256).max, submitted, path)));
        _checkOutcome(ok, result, expectedError);
    }

    // Keep failures visible to the invariant runner even with fail_on_revert disabled.
    function _checkOutcome(bool ok, bytes memory result, bytes4 expectedError) private {
        if (ok) {
            if (expectedError != bytes4(0)) unexpectedSuccess = true;
        } else if (expectedError == bytes4(0) || result.length != 4 || bytes4(result) != expectedError) {
            unexpectedRevert = true;
        }
    }
}

/// forge-config: default.invariant.runs = 256
contract TimeLockMerkleDropH21CustodyInvariantTest is DropFixture {
    TimeLockMerkleDropH21 private vault;
    H21CustodyHandler private handler;

    function setUp() public override {
        super.setUp();
        vault = drop;
        handler = new H21CustodyHandler(vault, leaves[0], _proof(0));
        vm.warp(vault.UNLOCK_AT() - 1);
        targetContract(address(handler));
    }

    function invariant_expectedCallsSucceedAndFailuresReturnTheRightError() public view {
        assertFalse(handler.unexpectedSuccess(), "forbidden call succeeded");
        assertFalse(handler.unexpectedRevert(), "valid call failed or wrong error");
    }

    function invariant_onlyTheSelectedRecipientGetsTheFullPayment() public view {
        assertEq(address(vault).balance, handler.outstanding(), "vault custody");
        assertEq(handler.actors(0).balance, handler.expectedPayout(0), "first recipient");
        assertEq(handler.actors(1).balance, handler.expectedPayout(1), "second recipient");
    }

    function invariant_claimRecordMatchesTheFirstEligibleCall() public view {
        uint256 index = type(uint256).max;
        (address caller, bytes32 leaf, uint64 at) = vault.claimRecord(index);
        bool claimed = handler.claimedAt() != 0;
        assertEq(vault.isClaimed(index), claimed);
        assertEq(caller, handler.claimant());
        assertEq(leaf, claimed ? leaves[0] : bytes32(0));
        assertEq(at, handler.claimedAt());
        assertEq(vault.totalSupply(), 0);
    }

    function afterInvariant() public {
        // Every history must allow a final withdrawal, including histories ending in a failed sweep.
        if (block.timestamp < vault.EXPIRES_AT()) vm.warp(vault.EXPIRES_AT());
        if (handler.outstanding() == 0) handler.fund(1, false);
        address payable to = handler.actors(0);
        uint256 expected = handler.expectedPayout(0) + handler.outstanding();
        vm.prank(vault.owner());
        vault.sweepAfterExpiry(to);
        assertEq(address(vault).balance, 0);
        assertEq(to.balance, expected);
        invariant_claimRecordMatchesTheFirstEligibleCall();
    }
}
