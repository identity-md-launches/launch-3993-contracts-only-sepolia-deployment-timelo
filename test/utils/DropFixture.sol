// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH21} from "../../src/TimeLockMerkleDropH21.sol";
import {MerkleTreeLib} from "./MerkleTreeLib.sol";

/// @notice Shared setup. Two instances of the contract are deployed:
///
/// - `shipped` is the contract exactly as built, with the real `MERKLE_ROOT`. The leaves behind that root are the
///   requester's and are not in this repository, so the only proof the tests can present for it is the trivial
///   one (the root itself with an empty proof).
/// - `drop` is the same runtime bytecode with the 32 bytes of the real root replaced by the root of a seven-leaf
///   test tree, so real multi-level proofs can be exercised against the shipped logic without adding a test hook
///   to the production contract. `setUp` asserts that the replacement happened and changed nothing else.
abstract contract DropFixture is Test {
    uint8 internal constant DROP_HOUR = 21;
    uint64 internal constant UNLOCK_AT = 1798725600;
    uint64 internal constant EXPIRES_AT = 1798812000;
    bytes32 internal constant REAL_ROOT = 0xc1cdb32978d33508c15b2352167019219ef1c07ddf88d7553c666f1390daa47f;
    address internal constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    uint256 internal constant LEAF_COUNT = 7;

    TimeLockMerkleDropH21 internal shipped;
    TimeLockMerkleDropH21 internal drop;

    bytes32[] internal leaves;
    address[] internal claimants;
    bytes32 internal testRoot;

    function setUp() public virtual {
        shipped = new TimeLockMerkleDropH21();
        drop = new TimeLockMerkleDropH21();

        for (uint256 i; i < LEAF_COUNT; ++i) {
            address claimant = makeAddr(string.concat("claimant-", vm.toString(i)));
            claimants.push(claimant);
            // Double-hashed, index- and claimant-bound leaves: the encoding the README recommends.
            leaves.push(keccak256(bytes.concat(keccak256(abi.encode(DROP_HOUR, i, claimant)))));
        }
        testRoot = MerkleTreeLib.root(leaves);

        uint256 replaced = _replaceRoot(address(drop), REAL_ROOT, testRoot);
        assertGt(replaced, 0, "root not found in runtime code");
        assertEq(drop.MERKLE_ROOT(), testRoot, "test root not installed");
        assertEq(shipped.MERKLE_ROOT(), REAL_ROOT, "shipped root changed");
        assertEq(address(drop).code.length, address(shipped).code.length, "runtime length changed");
    }

    function _proof(uint256 leafIndex) internal view returns (bytes32[] memory) {
        return MerkleTreeLib.proof(leaves, leafIndex);
    }

    function _emptyProof() internal pure returns (bytes32[] memory) {
        return new bytes32[](0);
    }

    function _claimAs(address caller, uint256 index, uint256 leafIndex) internal {
        vm.prank(caller);
        drop.claim(index, leaves[leafIndex], _proof(leafIndex));
    }

    function _assertRecord(
        TimeLockMerkleDropH21 target,
        uint256 index,
        address expectedClaimant,
        bytes32 expectedLeaf,
        uint64 expectedAt
    ) internal view {
        (address claimant, bytes32 leaf, uint64 claimedAt) = target.claimRecord(index);
        assertEq(claimant, expectedClaimant, "claimant");
        assertEq(leaf, expectedLeaf, "leaf");
        assertEq(claimedAt, expectedAt, "claimedAt");
    }

    function _assertUnclaimed(TimeLockMerkleDropH21 target, uint256 index) internal view {
        assertFalse(target.isClaimed(index), "claimed");
        _assertRecord(target, index, address(0), bytes32(0), 0);
    }

    /// @dev Rewrites every occurrence of `from` in `target`'s runtime code to `to`, keeping its storage.
    function _replaceRoot(address target, bytes32 from, bytes32 to) private returns (uint256 replaced) {
        bytes memory code = target.code;
        for (uint256 i; i + 32 <= code.length; ++i) {
            bytes32 word;
            assembly ("memory-safe") {
                word := mload(add(add(code, 32), i))
            }
            if (word == from) {
                assembly ("memory-safe") {
                    mstore(add(add(code, 32), i), to)
                }
                ++replaced;
                i += 31;
            }
        }
        vm.etch(target, code);
    }
}
