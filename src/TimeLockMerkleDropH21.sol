// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title TimeLockMerkleDropH21 (TLMD21)
/// @notice Hour 21 of 24 of the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
/// "Hour 21 - Base32 Purity: Zero, One, Eight, Nine Excluded by Law".
///
/// A non-token, time-locked Merkle claim vault. A claim is an on-chain record (bitmap bit, claimant, leaf and
/// timestamp, plus a `DropClaimed` event) that the caller presented a leaf and a proof that verify against
/// `MERKLE_ROOT` during the 24-hour window `[UNLOCK_AT, EXPIRES_AT)`. A claim moves no value: the contract mints
/// nothing, charges nothing and never pays a claimant.
///
/// The contract is not pausable, not upgradeable and has no proxy. Every parameter is a compile-time constant and
/// the constructor takes no arguments and reads no chain state, so it cannot revert on `block.timestamp`.
///
/// The only privileged function is `sweepAfterExpiry`, which lets the fixed `OWNER` move native ETH the contract
/// may have been sent, and only once the window has closed.
contract TimeLockMerkleDropH21 is ReentrancyGuard {
    // ---------------------------------------------------------------------------------------------------------
    // Constants
    // ---------------------------------------------------------------------------------------------------------

    /// @notice The hour of the 24-hour series this drop belongs to.
    uint8 public constant DROP_HOUR = 21;

    /// @notice First second at which `claim` succeeds: 2026-12-31T14:00:00Z.
    uint64 public constant UNLOCK_AT = 1798725600;

    /// @notice First second at which `claim` no longer succeeds: 2027-01-01T14:00:00Z (`UNLOCK_AT` + 86400).
    uint64 public constant EXPIRES_AT = 1798812000;

    /// @notice Root of the Merkle tree of this hour's leaves.
    bytes32 public constant MERKLE_ROOT = 0xc1cdb32978d33508c15b2352167019219ef1c07ddf88d7553c666f1390daa47f;

    /// @notice The launch owner. Fixed for the life of the contract: there is no transfer and no renounce.
    /// @dev A constant rather than `msg.sender`, because the launch factory is the deployer.
    address public constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    string private constant NAME = "TimeLockMerkleDropH21";
    string private constant SYMBOL = "TLMD21";

    // ---------------------------------------------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------------------------------------------

    struct ClaimRecord {
        address claimant; // slot 0, 20 bytes
        uint64 claimedAt; // slot 0, 8 bytes
        bytes32 leaf; // slot 1
    }

    /// @dev Packed claim bitmap: word `index >> 8`, bit `index & 0xff`.
    mapping(uint256 wordIndex => uint256 word) private _claimedBitmap;

    mapping(uint256 index => ClaimRecord record) private _claimRecords;

    // ---------------------------------------------------------------------------------------------------------
    // Events and errors
    // ---------------------------------------------------------------------------------------------------------

    /// @notice A leaf was claimed under `index` by `claimant`.
    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );

    /// @notice Native ETH was sent to the contract. It stays until the owner sweeps it after expiry.
    event NativeReceived(address indexed from, uint256 amount);

    /// @notice The owner swept the whole native ETH balance to `to` after expiry.
    event SweptAfterExpiry(address indexed to, uint256 amount);

    /// @notice `claim` was called before `UNLOCK_AT`.
    error NotYetUnlocked();
    /// @notice `claim` was called at or after `EXPIRES_AT`.
    error DropExpired();
    /// @notice `index` has already been claimed.
    error AlreadyClaimed();
    /// @notice `proof` is empty, or `leaf` and `proof` do not verify against `MERKLE_ROOT`.
    error InvalidProof();
    /// @notice The caller is not `OWNER`.
    error NotOwner();
    /// @notice `sweepAfterExpiry` was called before `EXPIRES_AT`.
    error NotYetExpired();
    /// @notice The sweep recipient is the zero address.
    error ZeroRecipient();
    /// @notice The sweep recipient is this contract itself.
    error SelfRecipient();
    /// @notice The contract holds no native ETH.
    error NothingToSweep();
    /// @notice The recipient refused the native ETH transfer.
    error SweepFailed();

    // ---------------------------------------------------------------------------------------------------------
    // Receiving ETH
    // ---------------------------------------------------------------------------------------------------------

    /// @notice Accepts optional native ETH. It is never paid to claimants; see `sweepAfterExpiry`.
    receive() external payable {
        emit NativeReceived(msg.sender, msg.value);
    }

    // ---------------------------------------------------------------------------------------------------------
    // Claiming
    // ---------------------------------------------------------------------------------------------------------

    /// @notice Records a claim of `leaf` under `index` for the caller.
    /// @dev Checks run in this order: `NotYetUnlocked`, `DropExpired`, `AlreadyClaimed`, `InvalidProof` (empty proof,
    /// or `MerkleProof.verify` false).
    /// The contract does not know how leaves are encoded, so it cannot tie `index` or the caller to `leaf`:
    /// that binding is the leaf encoding's and the off-chain reader's job (see the README).
    /// @param index Position in the claim bitmap; each index can be claimed once.
    /// @param leaf The Merkle leaf being claimed.
    /// @param proof Sibling hashes from `leaf` up to `MERKLE_ROOT` (OpenZeppelin sorted-pair keccak256).
    function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external {
        if (block.timestamp < UNLOCK_AT) revert NotYetUnlocked();
        if (block.timestamp >= EXPIRES_AT) revert DropExpired();

        uint256 wordIndex = index >> 8;
        uint256 mask = uint256(1) << (index & 0xff);
        uint256 word = _claimedBitmap[wordIndex];
        if (word & mask != 0) revert AlreadyClaimed();

        // An empty proof verifies only `leaf == MERKLE_ROOT`, and the root is public: accepting it would let anyone
        // occupy any index without holding a leaf. This hour's tree has more than one leaf, so every real leaf
        // has a non-empty proof.
        if (proof.length == 0) revert InvalidProof();
        if (!MerkleProof.verify(proof, MERKLE_ROOT, leaf)) revert InvalidProof();

        uint64 claimedAt = uint64(block.timestamp);
        _claimedBitmap[wordIndex] = word | mask;
        _claimRecords[index] = ClaimRecord({claimant: msg.sender, claimedAt: claimedAt, leaf: leaf});

        emit DropClaimed(DROP_HOUR, index, msg.sender, leaf, claimedAt);
    }

    // ---------------------------------------------------------------------------------------------------------
    // Owner: post-expiry sweep
    // ---------------------------------------------------------------------------------------------------------

    /// @notice Sends the contract's whole native ETH balance to `to`. Owner only, and only once
    /// `block.timestamp >= EXPIRES_AT`. May be called again if more ETH arrives later.
    /// @param to Recipient of the balance; must accept ETH.
    function sweepAfterExpiry(address payable to) external nonReentrant {
        if (msg.sender != OWNER) revert NotOwner();
        if (block.timestamp < EXPIRES_AT) revert NotYetExpired();
        if (to == address(0)) revert ZeroRecipient();
        if (to == address(this)) revert SelfRecipient();

        uint256 amount = address(this).balance;
        if (amount == 0) revert NothingToSweep();

        emit SweptAfterExpiry(to, amount);

        (bool sent,) = to.call{value: amount}("");
        if (!sent) revert SweepFailed();
    }

    // ---------------------------------------------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------------------------------------------

    /// @notice The contract's name. Metadata only: this is not a token.
    function name() external pure returns (string memory) {
        return NAME;
    }

    /// @notice The drop's symbol. Metadata only: this is not a token.
    function symbol() external pure returns (string memory) {
        return SYMBOL;
    }

    /// @notice Always zero: the drop has no token and mints nothing.
    function totalSupply() external pure returns (uint256) {
        return 0;
    }

    /// @notice The address allowed to call `sweepAfterExpiry`.
    function owner() external pure returns (address) {
        return OWNER;
    }

    /// @notice True while claims are accepted: `UNLOCK_AT <= block.timestamp < EXPIRES_AT`.
    function isWindowOpen() external view returns (bool) {
        return block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT;
    }

    /// @notice Whether `index` has been claimed.
    function isClaimed(uint256 index) public view returns (bool) {
        return _claimedBitmap[index >> 8] & (uint256(1) << (index & 0xff)) != 0;
    }

    /// @notice The claim stored under `index`; all zero if it has not been claimed.
    function claimRecord(uint256 index) external view returns (address claimant, bytes32 leaf, uint64 claimedAt) {
        ClaimRecord storage record = _claimRecords[index];
        return (record.claimant, record.leaf, record.claimedAt);
    }

    /// @notice Whether `leaf` and `proof` verify against `MERKLE_ROOT`. Independent of time and claim state.
    function verifyLeaf(bytes32 leaf, bytes32[] calldata proof) external pure returns (bool) {
        return MerkleProof.verify(proof, MERKLE_ROOT, leaf);
    }
}
