// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Test-only Merkle tree builder, written independently of OpenZeppelin's verifier so the two check each
/// other. Pairs are hashed sorted (commutative keccak256 of 64 bytes); an unpaired node is promoted unchanged.
library MerkleTreeLib {
    function hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    function nextLayer(bytes32[] memory layer) internal pure returns (bytes32[] memory next) {
        uint256 n = layer.length;
        next = new bytes32[]((n + 1) / 2);
        for (uint256 i; i < n; i += 2) {
            next[i / 2] = i + 1 < n ? hashPair(layer[i], layer[i + 1]) : layer[i];
        }
    }

    function root(bytes32[] memory leaves) internal pure returns (bytes32) {
        require(leaves.length > 0, "no leaves");
        bytes32[] memory layer = leaves;
        while (layer.length > 1) {
            layer = nextLayer(layer);
        }
        return layer[0];
    }

    function proof(bytes32[] memory leaves, uint256 index) internal pure returns (bytes32[] memory out) {
        require(index < leaves.length, "no such leaf");
        bytes32[] memory buffer = new bytes32[](256);
        uint256 length;
        bytes32[] memory layer = leaves;
        while (layer.length > 1) {
            uint256 sibling = index ^ 1;
            if (sibling < layer.length) buffer[length++] = layer[sibling];
            layer = nextLayer(layer);
            index >>= 1;
        }
        out = new bytes32[](length);
        for (uint256 i; i < length; ++i) {
            out[i] = buffer[i];
        }
    }
}
