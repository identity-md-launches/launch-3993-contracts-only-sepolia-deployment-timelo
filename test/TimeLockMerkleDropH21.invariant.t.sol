// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH21} from "../src/TimeLockMerkleDropH21.sol";
import {DropFixture} from "./utils/DropFixture.sol";
import {MerkleTreeLib} from "./utils/MerkleTreeLib.sol";

/// @dev Drives the drop with random claims, deposits, sweeps and time steps, and keeps its own books.
contract DropHandler is Test {
    struct Ghost {
        address claimant;
        bytes32 leaf;
        uint64 claimedAt;
    }

    uint64 private constant UNLOCK_AT = 1798725600;
    uint64 private constant EXPIRES_AT = 1798812000;
    address private constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    TimeLockMerkleDropH21 private immutable drop;
    bytes32[] private leaves;

    uint256[] public claimedIndexes;
    mapping(uint256 index => Ghost ghost) public ghosts;
    mapping(uint256 index => bool seen) private seen;

    uint256 public deposited;
    uint256 public swept;
    bool public claimedOutsideWindow;
    bool public claimedWrongly;
    bool public sweptBeforeExpiry;
    bool public sweptByStranger;

    constructor(TimeLockMerkleDropH21 drop_, bytes32[] memory leaves_) {
        drop = drop_;
        leaves = leaves_;
    }

    function claimedCount() external view returns (uint256) {
        return claimedIndexes.length;
    }

    function step(uint256 secondsForward) external {
        vm.warp(block.timestamp + bound(secondsForward, 0, 8 hours));
    }

    function claim(uint256 indexSeed, uint256 leafSeed, address caller, bool reuseIndex, bool spoilProof) external {
        uint256 index = reuseIndex && claimedIndexes.length > 0
            ? claimedIndexes[indexSeed % claimedIndexes.length]
            : bound(indexSeed, 0, 600);
        uint256 leafIndex = leafSeed % leaves.length;
        bytes32[] memory proof = MerkleTreeLib.proof(leaves, leafIndex);
        if (spoilProof) proof[0] = ~proof[0];

        vm.prank(caller);
        try drop.claim(index, leaves[leafIndex], proof) {
            if (block.timestamp < UNLOCK_AT || block.timestamp >= EXPIRES_AT) claimedOutsideWindow = true;
            if (seen[index] || spoilProof) claimedWrongly = true;
            seen[index] = true;
            ghosts[index] = Ghost(caller, leaves[leafIndex], uint64(block.timestamp));
            claimedIndexes.push(index);
        } catch {}
    }

    function deposit(uint256 amount) external {
        amount = bound(amount, 0, 10 ether);
        vm.deal(address(this), amount);
        (bool ok,) = address(drop).call{value: amount}("");
        if (ok) deposited += amount;
    }

    function sweep(bool asOwner, uint256 recipientKey) external {
        address payable recipient = payable(vm.addr(bound(recipientKey, 1, 1000)));
        uint256 balance = address(drop).balance;
        vm.prank(asOwner ? OWNER : address(0xBEEF));
        try drop.sweepAfterExpiry(recipient) {
            if (!asOwner) sweptByStranger = true;
            if (block.timestamp < EXPIRES_AT) sweptBeforeExpiry = true;
            swept += balance;
        } catch {}
    }
}

contract TimeLockMerkleDropH21InvariantTest is DropFixture {
    DropHandler internal handler;

    function setUp() public override {
        super.setUp();
        handler = new DropHandler(drop, leaves);
        // Start close enough to the window that a run crosses the unlock and, often, the expiry.
        vm.warp(UNLOCK_AT - 2 hours);
        targetContract(address(handler));
    }

    function invariant_claimsOnlyInsideTheWindowAndOncePerIndex() public view {
        assertFalse(handler.claimedOutsideWindow(), "claim outside window");
        assertFalse(handler.claimedWrongly(), "index claimed twice or with a bad proof");
    }

    function invariant_sweepOnlyByOwnerAfterExpiry() public view {
        assertFalse(handler.sweptBeforeExpiry(), "swept before expiry");
        assertFalse(handler.sweptByStranger(), "swept by a stranger");
    }

    function invariant_balanceIsDepositsMinusSweeps() public view {
        assertEq(address(drop).balance, handler.deposited() - handler.swept());
        if (block.timestamp < EXPIRES_AT) assertEq(handler.swept(), 0);
    }

    function invariant_recordsNeverChange() public view {
        uint256 count = handler.claimedCount();
        for (uint256 i; i < count; ++i) {
            uint256 index = handler.claimedIndexes(i);
            (address claimant, bytes32 leaf, uint64 claimedAt) = handler.ghosts(index);
            assertTrue(drop.isClaimed(index));
            _assertRecord(drop, index, claimant, leaf, claimedAt);
            assertTrue(claimedAt >= UNLOCK_AT && claimedAt < EXPIRES_AT);
        }
    }

    function invariant_constantsAndSupplyNeverChange() public view {
        assertEq(drop.totalSupply(), 0);
        assertEq(drop.owner(), OWNER);
        assertEq(drop.MERKLE_ROOT(), testRoot);
        assertEq(drop.UNLOCK_AT(), UNLOCK_AT);
        assertEq(drop.EXPIRES_AT(), EXPIRES_AT);
    }
}
