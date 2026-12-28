# TimeLockMerkleDropH21 (TLMD21)

Hour 21 of 24 of the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
"Hour 21 — Base32 Purity: Zero, One, Eight, Nine Excluded by Law".

`TimeLockMerkleDropH21` is a single, standalone Solidity 0.8.24 contract for Sepolia. It is a non-token,
time-locked Merkle claim vault: during one fixed 24-hour window, anyone who presents a leaf and a Merkle proof
that verify against the baked-in root gets a permanent on-chain claim record. It mints nothing, charges nothing,
pays nothing to claimants, cannot be paused and cannot be upgraded.

## Deployment parameters

All of them are compile-time constants in `src/TimeLockMerkleDropH21.sol`. The constructor takes **no arguments**,
reads no chain state and calls nothing, so it cannot revert on `block.timestamp` (or on anything else).

| Constant      | Value                                                                | Meaning                                         |
| ------------- | -------------------------------------------------------------------- | ----------------------------------------------- |
| `DROP_HOUR`   | `21`                                                                 | Hour of the series                              |
| `UNLOCK_AT`   | `1798725600` (2026-12-31T14:00:00Z)                                  | First second a claim succeeds                   |
| `EXPIRES_AT`  | `1798812000` (2027-01-01T14:00:00Z)                                  | First second a claim fails; `UNLOCK_AT + 86400` |
| `MERKLE_ROOT` | `0xc1cdb32978d33508c15b2352167019219ef1c07ddf88d7553c666f1390daa47f` | Root of this hour's leaves                      |
| `OWNER`       | `0x293a101C65A367263141E0F354f1c6fCD190CEf3`                         | The launch owner; may sweep ETH after expiry    |
| `symbol()`    | `"TLMD21"`                                                           | Metadata only                                   |
| `name()`      | `"TimeLockMerkleDropH21"`                                            | Metadata only                                   |
| `totalSupply()` | `0`                                                                | Always zero: there is no token                  |

Launch facts:

- Chain: Sepolia (chain id 11155111).
- Contract name for the launch manifest: `TimeLockMerkleDropH21`, with an empty constructor argument list. This
  repository deliberately contains no `launch.json`; the launch's manifest step writes it.
- Compiler: solc 0.8.24, EVM version `cancun`, optimizer on (200 runs), `bytecode_hash = "none"` (`foundry.toml`).
- Runtime size is about 2.6 kB; no `DELEGATECALL`, `CALLCODE` or `SELFDESTRUCT`; no linked libraries.

## Interface

| Function | Who | Behaviour |
| --- | --- | --- |
| `claim(uint256 index, bytes32 leaf, bytes32[] proof)` | anyone | Records a claim; see the rules below |
| `sweepAfterExpiry(address payable to)` | `OWNER` only | Sends the whole ETH balance to `to` once `block.timestamp >= EXPIRES_AT` |
| `isWindowOpen()` | view | `block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT` |
| `isClaimed(uint256 index)` | view | Whether the index has been claimed (packed bitmap) |
| `claimRecord(uint256 index)` | view | `(address claimant, bytes32 leaf, uint64 claimedAt)`; all zero if unclaimed |
| `verifyLeaf(bytes32 leaf, bytes32[] proof)` | pure | `MerkleProof.verify(proof, MERKLE_ROOT, leaf)`; ignores time and claim state |
| `symbol()`, `name()`, `totalSupply()`, `owner()` | pure | Fixed values from the table above |
| `receive()` | anyone | Accepts ETH and emits `NativeReceived` |

Events:

- `DropClaimed(uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt)`
- `NativeReceived(address indexed from, uint256 amount)`
- `SweptAfterExpiry(address indexed to, uint256 amount)`

### `claim` rules

Checks run in exactly this order, and the first that fails decides the error:

1. `NotYetUnlocked()` if `block.timestamp < UNLOCK_AT`
2. `DropExpired()` if `block.timestamp >= EXPIRES_AT`
3. `AlreadyClaimed()` if `index` is already set in the bitmap
4. `InvalidProof()` if `proof` is empty, or if `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` is false

The empty-proof refusal exists because `MerkleProof.verify` with an empty proof accepts exactly
`leaf == MERKLE_ROOT`, and the root is public: without it anyone could occupy every index without holding a leaf.
**Assumption:** this hour's tree has at least two leaves, so every real leaf has a non-empty proof. A one-leaf
tree (leaf equal to the root) could not be claimed. `verifyLeaf` stays exactly as specified and still returns
true for the root with an empty proof.

On success the bit for `index` is set, `(msg.sender, leaf, uint64(block.timestamp))` is stored and `DropClaimed`
is emitted. `claim` is not payable and makes no external call. A record is never overwritten or deleted.

So a claim at `UNLOCK_AT - 1` reverts, at `UNLOCK_AT` and at `EXPIRES_AT - 1` succeeds, and at `EXPIRES_AT`
reverts.

### `sweepAfterExpiry` rules

Checks in order: `NotOwner()`, `NotYetExpired()` (`block.timestamp < EXPIRES_AT`), `ZeroRecipient()`,
`SelfRecipient()` (`to` is the contract itself, which would log a sweep that moves nothing),
`NothingToSweep()` (zero balance), then the transfer, which reverts with `SweepFailed()` if the recipient refuses
it. The function is `nonReentrant` (OpenZeppelin `ReentrancyGuard`). It can be called again if more ETH arrives
after a sweep.

## What a claim does and does not prove

These follow from the requested interface, where the caller supplies the leaf and the contract knows only the
root. They are stated here so nobody relies on more than the contract enforces. Each is pinned by a test named
`test_documented_*`.

- **A claim is a record, not a payment.** Whatever the claimant receives for it is delivered off chain, or by
  another contract that reads `claimRecord` / `DropClaimed`.
- **The claimant is whoever sent the transaction.** The contract cannot check that `msg.sender` is the person a
  leaf was meant for. A proof seen in the public mempool can be copied and submitted first by someone else.
  If that matters, each leaf should commit to its claimant's address (and to the index), and whoever acts on a
  record must check `claimant` and `index` against the leaf's preimage.
- **Uniqueness is per index, not per leaf, and the index is not authenticated.** The contract does not know
  the leaf encoding, so it cannot check that `index` (or the caller) is the one a leaf commits to. The same
  valid leaf can be recorded under several indexes, and any index (the full `uint256` range) can be taken with
  any valid leaf. Once proofs are published, someone holding a published proof (or an inner node and the rest
  of its path) can therefore occupy an index that belongs to another leaf, and that index's real holder then
  gets `AlreadyClaimed`. **Readers must not treat an index as reserved for its leaf:** accept a claim as a valid
  `(leaf, claimant)` record under whatever index it was stored, check `leaf` against the published leaf set and
  `claimant` against the leaf's preimage, and use the earliest such `DropClaimed` per leaf. A holder whose
  intended index was taken can claim the same leaf under any free index. Without published proofs nobody can
  occupy an index, since an empty proof is refused and any other proof needs tree data.
- **`MerkleProof.verify` accepts any node of the tree**, not only the leaves the tree was built from: an inner
  node with the remainder of its path verifies (and `verifyLeaf` accepts `MERKLE_ROOT` with an empty proof,
  which `claim` refuses). Inner nodes
  become public as soon as any proof is published. A reader must therefore check a record's `leaf` against the
  published leaf set. Double-hashed leaves, as produced by
  `@openzeppelin/merkle-tree`, keep an inner node from ever having a meaningful preimage.

## Owner powers and trust assumptions

- The owner is the constant `OWNER`, the wallet named as owner for this launch. It is never the deployer:
  the contract does not read `msg.sender` or `tx.origin` in its constructor.
- The owner's only power is `sweepAfterExpiry`: moving native ETH that is in the contract, to an address of its
  choice, at or after `EXPIRES_AT`. Before that moment nobody, the owner included, can move ETH out.
- The owner cannot pause, change the root or the times, block or undo a claim, mint, upgrade or destroy the
  contract. There is no ownership transfer and no renounce: the owner address is fixed for good.
- If the owner's key is lost, ETH in the contract stays there forever. Claims are unaffected.

## Native ETH

Funding the contract is optional and has no effect on claims. ETH can be sent at any time through a plain
transfer (`receive`); it is never paid to claimants and is not refundable to the sender. After expiry all of it,
whoever sent it, is the owner's to sweep. ETH forced in without a call (for example as a block reward recipient)
is swept the same way. There is no rescue function for ERC-20 or NFT tokens: tokens sent to this address are
stuck.

## Assumptions and choices

| Topic | Choice | Why |
| --- | --- | --- |
| Owner | Constant launch owner, no constructor argument | The brief requires zero constructor arguments, and the factory, not the owner, deploys |
| Ownership transfer | None | The brief allows no admin power beyond the post-expiry sweep |
| Merkle hashing | OpenZeppelin `MerkleProof.verify`: sorted-pair keccak256 | Required by the brief |
| Leaf encoding | Opaque `bytes32` supplied by the caller | The brief gives the root only; the contract cannot know the encoding |
| Empty sweep | Reverts with `NothingToSweep()` | So a pointless transaction fails at gas estimation |
| Sweep recipient | Zero address refused; a refusing recipient reverts the sweep | The owner can retry with another recipient |
| `name()` | Added next to the requested `symbol()` and `totalSupply()` | So explorers show the contract's name |
| `block.timestamp` | Used directly for both bounds | A block proposer can shift it by seconds; that only matters within seconds of either bound |

## Operational responsibilities

For the requester, before launch:

- Make sure `MERKLE_ROOT` was built the way OpenZeppelin verifies it: pairs sorted before hashing with
  keccak256 (`@openzeppelin/merkle-tree`, or `merkletreejs` with `sortPairs: true`). A root built any other way
  cannot be claimed against, and the root cannot be changed after deployment. `verifyLeaf` is pure, so a real
  leaf and proof can be checked against the built contract before anything is deployed.
- The window is fixed in UTC. A deployment after `UNLOCK_AT` shortens the usable window, and a deployment at or
  after `EXPIRES_AT` can never be claimed from. The constructor accepts both, by design.

For the requester, during and after the window:

- Publish the leaves and their proofs, and each leaf's index, to the people meant to claim. The contract stores
  none of them.
- Interpret records off chain as described under "What a claim does and does not prove".
- After `EXPIRES_AT`, if ETH was sent to the contract, call `sweepAfterExpiry(to)` from the owner wallet.

## After launch

Nothing has to be set. The contract has no setters, no outside dependencies and no configuration: it is
complete the moment it is deployed.

## Build and test

```sh
forge build
forge test
forge fmt --check
```

Dependencies are vendored as ordinary files under `lib/` (no submodules), so all three run without network:

- `lib/forge-std`: forge-std v1.11.0 (`src/` only).
- `lib/openzeppelin-contracts`: OpenZeppelin Contracts v5.4.0, only the three files the contract uses
  (`utils/ReentrancyGuard.sol`, `utils/cryptography/MerkleProof.sol`, `utils/cryptography/Hashes.sol`).

Tests (unit and fuzz tests, plus one stateful suite checking 5 invariants):

- `test/TimeLockMerkleDropH21.t.sol`: unit and `vm.warp` tests. Revert at `UNLOCK_AT - 1`, claims at `UNLOCK_AT`
  and `EXPIRES_AT - 1`, revert at `EXPIRES_AT`, duplicate claims, error precedence, bad proofs (wrong leaf,
  another leaf's proof, tampered, truncated, extended, empty), bitmap word boundaries, the sweep's owner, time,
  recipient and reentrancy gates, ETH receipt, and the absence of pause, upgrade and ownership functions.
- `test/TimeLockMerkleDropH21.fuzz.t.sol`: fuzz tests over timestamps, indexes, callers, leaves, proofs, tree
  sizes and sweep amounts.
- `test/TimeLockMerkleDropH21.invariant.t.sol`: a stateful run of random claims, deposits, sweeps and time
  steps, checking that claims only land inside the window and once per index, records never change, and ETH only
  leaves through an owner sweep after expiry.
- `test/Deployment.t.sol`: CREATE2 deployment from the creation code alone at several timestamps, the owner
  check, the deploy script's function, and the runtime opcode and size scan.

How the tests reach real proofs: the leaves behind the real `MERKLE_ROOT` are the requester's and are not in
this repository. The fixture (`test/utils/DropFixture.sol`) therefore deploys the contract twice. `shipped` is
the bytecode as built, tested with everything that does not need a real leaf, including the refusal of
the root with an empty proof. `drop` is the same runtime bytecode with only the 32 bytes of the root replaced by the root of a
seven-leaf test tree, so multi-level proofs run against the shipped logic without a test hook in the production
contract. No test presents one of the requester's real leaves.

`script/Deploy.s.sol` is a rehearsal aid only. The launch deploys the contract from its bytecode through the
project factory; this repository broadcasts nothing and holds no keys.

## Review status

Passing tests are not a security audit. No static analyser (Slither, Mythril) was run in this workspace. The
contract holds no claimant funds, but an independent review before release is still the launch's process.
