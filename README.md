# VoirDireX

VoirDireX is a Clarity smart contract deployed on the Stacks blockchain that brings impartial, tamper-resistant jury selection on-chain. Each legal case defines a candidate pool, a judge-administered voir-dire challenge phase, and a verifiable random draw using committed block hashes and reservoir sampling to seat the final jury panel.

---

## Table of Contents

- [Overview](#overview)
- [Features](#features)
- [Case Lifecycle](#case-lifecycle)
- [Contract Reference](#contract-reference)
  - [Constants](#constants)
  - [Data Structures](#data-structures)
  - [Read-Only Functions](#read-only-functions)
  - [Public Functions](#public-functions)
- [Error Codes](#error-codes)
- [Randomness Model](#randomness-model)
- [Installation](#installation)
- [Deployment](#deployment)
- [Usage Example](#usage-example)
- [Security Considerations](#security-considerations)
- [License](#license)

---

## Overview

Traditional jury selection is opaque and susceptible to human bias. VoirDireX encodes the entire voir-dire process — registration, cause excusals, peremptory challenges, and the final random draw — as auditable, deterministic on-chain state transitions. Any observer can verify that the seated jury was drawn fairly from the eligible pool using a block hash that was unknowable at the time the draw was committed.

---

## Features

- **On-chain case management.** The contract owner creates cases with a configurable jury size, peremptory limit, and challenge window.
- **Open candidate registration.** Any principal may register as a jury candidate while a case is in the OPEN phase.
- **Structured challenge phase.** A designated judge may remove candidates for cause (unlimited) or exercise peremptory challenges on behalf of either side, each side bounded by a configurable strike limit.
- **Verifiable random draw.** Jury selection uses reservoir sampling seeded by a committed future block hash XOR'd with case-specific entropy, making manipulation computationally infeasible.
- **Deterministic enumeration.** Candidates are stored in insertion-order indices so the draw iterates the pool in a fully reproducible sequence.
- **Emergency close.** The contract owner may force-close any case without a draw, modeling mistrials or administrative voids.
- **Two-step ownership transfer.** A `propose-owner` pattern records a pending new owner, preventing accidental ownership loss.
- **Hard capacity limits.** Up to 1,000 cases, 200 candidates per case, 24 jurors, and 12 peremptory strikes per side.

---

## Case Lifecycle

```
[OPEN] --> open-challenge-phase --> [CHALLENGE] --> finalize-challenge-phase --> [DRAWABLE] --> draw-jury --> [CLOSED]
                                                                                                    ^
                                         close-case-emergency (from any status) -------------------+
```

| Status | Code | Description |
|---|---|---|
| OPEN | `u1` | Case accepts candidate registrations |
| CHALLENGE | `u2` | Voir-dire challenge phase; no new registrations |
| DRAWABLE | `u3` | Challenge phase closed; awaiting random draw |
| CLOSED | `u4` | Jury seated and case locked, or emergency closed |

---

## Contract Reference

### Constants

| Name | Value | Description |
|---|---|---|
| `MAX-JURY-SIZE` | `u24` | Maximum jurors that can be seated |
| `MAX-PEREMPTORY` | `u12` | Maximum peremptory challenges per side |
| `MAX-POOL-SIZE` | `u200` | Maximum candidates per case |
| `MAX-CASES` | `u1000` | Maximum total cases the contract can hold |

---

### Data Structures

#### `cases` map

Keyed by `{ case-id: uint }`.

| Field | Type | Description |
|---|---|---|
| `title` | `string-ascii 128` | Human-readable case name |
| `judge` | `principal` | Principal authorized to administer challenges |
| `jury-size` | `uint` | Number of jurors to seat |
| `peremptory-limit` | `uint` | Maximum peremptory strikes per side |
| `pool-count` | `uint` | Total registered candidates |
| `excused-count` | `uint` | Candidates removed for cause |
| `challenged-count` | `uint` | Candidates removed by peremptory challenge |
| `status` | `uint` | Current lifecycle status code |
| `created-at-block` | `uint` | Block height at case creation |
| `challenge-end-block` | `uint` | Block height at which the challenge window closes |
| `seed-block` | `uint` | Block whose hash seeds the random draw |
| `jury-drawn` | `bool` | Whether the final draw has been executed |

#### `candidates` map

Keyed by `{ case-id: uint, candidate: principal }`.

| Field | Type | Description |
|---|---|---|
| `index` | `uint` | 1-based registration order |
| `excused` | `bool` | Removed for cause by judge |
| `challenged` | `bool` | Removed by peremptory challenge |
| `seated` | `bool` | Selected as juror in the final draw |

#### `candidate-by-index` map

Keyed by `{ case-id: uint, index: uint }`. Stores `{ candidate: principal }` for deterministic pool enumeration during the draw.

#### `peremptory-used` map

Keyed by `{ case-id: uint, prosecution: bool }`. Stores `{ count: uint }` tracking strikes consumed by each side.

---

### Read-Only Functions

#### `get-case`

```clarity
(get-case (case-id uint))
```

Returns the raw case record for `case-id`, or `none` if not found.

---

#### `get-candidate`

```clarity
(get-candidate (case-id uint) (who principal))
```

Returns the raw candidate record for `who` in `case-id`, or `none` if not registered.

---

#### `get-candidate-by-index`

```clarity
(get-candidate-by-index (case-id uint) (index uint))
```

Returns the `{ candidate: principal }` entry at position `index` in the pool, or `none`.

---

#### `get-peremptory-used`

```clarity
(get-peremptory-used (case-id uint) (prosecution bool))
```

Returns `{ count: uint }` representing how many peremptory challenges the given side has consumed. Defaults to `{ count: u0 }` if no challenges have been recorded.

---

#### `get-case-count`

```clarity
(get-case-count)
```

Returns the total number of cases created so far as a `uint`.

---

#### `is-eligible`

```clarity
(is-eligible (case-id uint) (who principal))
```

Returns `true` if `who` is registered and has neither been excused nor challenged. Returns `false` otherwise.

---

#### `is-juror`

```clarity
(is-juror (case-id uint) (who principal))
```

Returns `true` if `who` was selected as a juror in the final draw for `case-id`.

---

#### `get-case-summary`

```clarity
(get-case-summary (case-id uint))
```

Returns an enriched optional summary tuple including all case fields plus a computed `eligible-count` (pool minus excused minus challenged). Returns `none` if the case does not exist.

---

#### `get-candidate-status`

```clarity
(get-candidate-status (case-id uint) (who principal))
```

Returns an optional tuple with all candidate record fields plus a computed `eligible` boolean. Returns `none` if not registered.

---

#### `get-pending-owner`

```clarity
(get-pending-owner)
```

Returns the `(optional principal)` stored as a pending ownership transfer target.

---

### Public Functions

#### `create-case`

```clarity
(create-case
  (title              (string-ascii 128))
  (judge              principal)
  (jury-size          uint)
  (peremptory-limit   uint)
  (challenge-duration uint))
```

**Caller:** Contract owner only.

Creates a new case in STATUS-OPEN. Returns `(ok uint)` with the new case ID, or an error.

| Parameter | Constraints | Description |
|---|---|---|
| `title` | Max 128 ASCII characters | Descriptive case name |
| `judge` | Any valid principal | Principal who will administer challenges |
| `jury-size` | `u2` to `u24` | Number of jurors to seat |
| `peremptory-limit` | `u1` to `u12` | Max peremptory strikes per side |
| `challenge-duration` | `u10` to `u10000` | Duration in blocks for the challenge window |

---

#### `open-challenge-phase`

```clarity
(open-challenge-phase (case-id uint) (challenge-duration uint))
```

**Caller:** Case judge only.

Transitions the case from STATUS-OPEN to STATUS-CHALLENGE and sets `challenge-end-block` to `current-block + challenge-duration`. No new candidates may register after this point.

| Parameter | Constraints | Description |
|---|---|---|
| `case-id` | Existing case in STATUS-OPEN | Target case |
| `challenge-duration` | `u10` to `u10000` | Duration in blocks for the challenge window |

---

#### `finalize-challenge-phase`

```clarity
(finalize-challenge-phase (case-id uint))
```

**Caller:** Case judge only.

Closes the challenge phase once `stacks-block-height >= challenge-end-block`. Validates that at least `jury-size` eligible candidates remain, then commits `seed-block = current-block + 1` and advances the case to STATUS-DRAWABLE.

---

#### `close-case-emergency`

```clarity
(close-case-emergency (case-id uint))
```

**Caller:** Contract owner only.

Immediately forces the case to STATUS-CLOSED without executing a draw. Intended for mistrials or administrative cancellations.

---

#### `register-candidate`

```clarity
(register-candidate (case-id uint))
```

**Caller:** Any principal.

Registers `tx-sender` as a jury candidate in the given case. Valid only while the case is STATUS-OPEN and the pool has fewer than `MAX-POOL-SIZE` entries. Returns `(ok uint)` with the assigned 1-based pool index.

---

#### `excuse-for-cause`

```clarity
(excuse-for-cause (case-id uint) (candidate principal))
```

**Caller:** Case judge only.

Removes `candidate` from the eligible pool for cause during the STATUS-CHALLENGE phase. There is no limit on cause excusals. Increments `excused-count` on the case.

---

#### `peremptory-challenge`

```clarity
(peremptory-challenge (case-id uint) (candidate principal) (prosecution bool))
```

**Caller:** Case judge only.

Exercises a peremptory strike against `candidate` on behalf of the prosecution (`prosecution = true`) or defense (`prosecution = false`). Each side is limited to `peremptory-limit` strikes. Increments both the side's used count and the case's `challenged-count`.

| Parameter | Description |
|---|---|
| `case-id` | Target case in STATUS-CHALLENGE |
| `candidate` | Registered, non-excused, non-challenged principal to strike |
| `prosecution` | `true` for prosecution side, `false` for defense side |

---

#### `draw-jury`

```clarity
(draw-jury (case-id uint))
```

**Caller:** Any principal.

Executes the random jury draw. May be called by anyone once the case is STATUS-DRAWABLE and `stacks-block-height > seed-block` so the committed block hash is available. Uses reservoir sampling over all 200 pool indices to mark exactly `jury-size` eligible candidates as `seated = true`, then locks the case to STATUS-CLOSED.

Pre-conditions checked:
- Case must be STATUS-DRAWABLE
- Jury must not already have been drawn
- `stacks-block-height` must be strictly greater than `seed-block`
- Eligible candidate count must be at least `jury-size`

---

#### `propose-owner`

```clarity
(propose-owner (new-owner principal))
```

**Caller:** Contract owner only.

Records `new-owner` as the pending ownership transfer target in the `pending-owner` data var. Full enforcement of the acceptance step requires migrating `CONTRACT-OWNER` to a data var in a future contract version.

---

## Error Codes

| Code | Constant | Description |
|---|---|---|
| `u100` | `ERR-NOT-OWNER` | Caller is not the contract owner |
| `u101` | `ERR-CASE-NOT-FOUND` | No case exists with the given ID |
| `u102` | `ERR-CASE-ALREADY-EXISTS` | Case ID collision (internal guard) |
| `u103` | `ERR-CASE-NOT-OPEN` | Operation requires STATUS-OPEN |
| `u104` | `ERR-CASE-NOT-IN-CHALLENGE` | Operation requires STATUS-CHALLENGE |
| `u105` | `ERR-CASE-NOT-DRAWABLE` | Operation requires STATUS-DRAWABLE |
| `u106` | `ERR-ALREADY-REGISTERED` | Candidate has already registered for this case |
| `u107` | `ERR-NOT-REGISTERED` | Candidate is not registered for this case |
| `u108` | `ERR-CANDIDATE-EXCUSED` | Candidate has already been excused for cause |
| `u109` | `ERR-CANDIDATE-CHALLENGED` | Candidate has already been peremptorily challenged |
| `u110` | `ERR-CHALLENGE-LIMIT` | Side has exhausted its peremptory challenge allowance |
| `u111` | `ERR-POOL-TOO-SMALL` | Eligible candidates fewer than required jury size |
| `u112` | `ERR-UNAUTHORIZED` | Caller is not the authorized judge for this case |
| `u113` | `ERR-INVALID-PARAM` | A parameter is outside its permitted range |
| `u114` | `ERR-ALREADY-DRAWN` | Jury draw has already been executed for this case |

---

## Randomness Model

VoirDireX derives its random seed in two stages.

**Commitment.** When `finalize-challenge-phase` is called, the contract records `seed-block = stacks-block-height + 1`. At this point the hash of that future block is unknown to all parties, making pre-image attacks impossible.

**Derivation.** When `draw-jury` is called (after `seed-block` has been mined), the contract reads the 16-byte prefix of the block's `id-header-hash`, interprets it as a big-endian unsigned integer, and XORs it with case-specific values:

```
seed = (hash_uint XOR (case-id * 999983)) XOR (pool-count * 100003)
```

This ensures cases sharing the same seed block receive distinct seeds.

**Draw algorithm.** The contract runs a one-pass reservoir sampling algorithm (fold over indices `u1` through `u200`) using a linear congruential generator (Knuth multiplier `6364136223846793005`, increment `1442695040888963407`, modulus `2^128 - 1`) to advance state at each step. For each eligible candidate the pick rule is:

```
if (seed mod eligible-remaining) < seats-remaining  =>  seat this candidate
```

This yields a uniformly random subset of exactly `jury-size` candidates from the eligible pool without requiring a second pass or external oracle.

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.x or later
- [Node.js](https://nodejs.org/) v18 or later (for Clarinet integration tests)
- [Git](https://git-scm.com/)

### Install Clarinet

**macOS (Homebrew)**

```bash
brew install clarinet
```

**Linux / Windows (via Cargo)**

```bash
cargo install clarinet
```

**Verify installation**

```bash
clarinet --version
```

### Clone the Repository

```bash
git clone https://github.com/your-org/voirdirex.git
cd voirdirex
```

### Project Structure

```
voirdirex/
  contracts/
    voirdirex.clar        # Main contract
  tests/
    voirdirex_test.ts     # Clarinet integration tests
  Clarinet.toml           # Project manifest
  settings/
    Devnet.toml
    Testnet.toml
    Mainnet.toml
```

### Check the Contract

```bash
clarinet check
```

### Run Tests

```bash
clarinet test
```

### Launch the REPL

```bash
clarinet console
```

---

## Deployment

### Devnet (local)

Start a local Stacks devnet environment:

```bash
clarinet integrate
```

The contract is automatically deployed to your local devnet according to `Clarinet.toml`. Use the Clarinet console or a connected wallet to interact.

### Testnet

1. Ensure `settings/Testnet.toml` contains your deployer address and that the account is funded with testnet STX from the [Stacks faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).

2. Deploy using the Stacks CLI:

```bash
stx deploy_contract \
  contracts/voirdirex.clar \
  voirdirex \
  200000 \
  0 \
  <your-private-key> \
  -t
```

3. Confirm deployment by searching for your deployer address on the [Stacks Testnet Explorer](https://explorer.hiro.so/?chain=testnet).

### Mainnet

1. Fund your deployer address with sufficient STX to cover the deployment fee (estimated 200,000 microSTX minimum; actual cost depends on contract size and network congestion).

2. Deploy using the Stacks CLI:

```bash
stx deploy_contract \
  contracts/voirdirex.clar \
  voirdirex \
  200000 \
  0 \
  <your-private-key>
```

3. Record the deployed contract identifier (`<deployer-address>.voirdirex`) for all subsequent interactions.

4. Verify on the [Stacks Mainnet Explorer](https://explorer.hiro.so/).

---

## Usage Example

The following walkthrough demonstrates the full lifecycle using Clarinet console commands. Replace principals with real addresses in production.

```clarity
;; --- Step 1: Contract owner creates a case ---
(contract-call? .voirdirex create-case
  "State v. Example"
  'ST2CY5V39NHDPWSXMW9QDT3HC3GD6Q6XX4CFRK9AG   ;; judge
  u12                                             ;; jury-size
  u3                                              ;; peremptory-limit per side
  u100)                                           ;; challenge-duration in blocks

;; --- Step 2: Candidates register (case-id = u1) ---
(contract-call? .voirdirex register-candidate u1)

;; --- Step 3: Judge opens the challenge phase ---
(contract-call? .voirdirex open-challenge-phase u1 u50)

;; --- Step 4: Judge removes a candidate for cause ---
(contract-call? .voirdirex excuse-for-cause u1
  'ST2JHG361ZXG51QTKY2NQCVBPPRRE2KZB1HR05NNC)

;; --- Step 5: Prosecution exercises a peremptory challenge ---
(contract-call? .voirdirex peremptory-challenge u1
  'ST2NEB84ASENDXKYGJPQW86YXQCEFEX2ZQPG87ND
  true)    ;; true = prosecution side

;; --- Step 6: After challenge-end-block, judge finalizes ---
(contract-call? .voirdirex finalize-challenge-phase u1)

;; --- Step 7: After seed-block is mined, anyone draws the jury ---
(contract-call? .voirdirex draw-jury u1)

;; --- Step 8: Verify a seated juror ---
(contract-call? .voirdirex is-juror u1
  'ST2REHHS5J3CERCRBEPMGH7921Q6PYKAADT7JP2VB)
```

---

## Security Considerations

**Block hash manipulation.** The seed block is committed one block in advance. A miner with control over block `seed-block` could theoretically withhold the block or choose a favorable coinbase, though the economic cost of withholding a Stacks block substantially outweighs any realistic benefit from influencing jury selection.

**CONTRACT-OWNER is tx-sender at deploy time.** `CONTRACT-OWNER` is a compile-time constant. The `propose-owner` function records a pending owner, but full trustless transfer requires migrating `CONTRACT-OWNER` to a `define-data-var` in a future upgrade.

**Judge trust.** The judge principal has unilateral power to excuse candidates for cause and to record peremptory challenges on behalf of both sides. In production deployments the judge role should be assigned to a multisig or a dedicated administrative contract.

**Pool iteration bound.** `draw-jury` always iterates all 200 pool slots regardless of actual pool size. This keeps the transaction cost predictable but means the function consumes near-maximum compute for every draw. Ensure the deploying chain has sufficient block limits for this operation.

**Integer overflow.** Clarity arithmetic is checked by default; overflow and division-by-zero abort with a runtime error rather than wrapping. The LCG operates modulo `2^128 - 1`, which is representable as a Clarity `uint`.

---

## License

This project is released under the MIT License. See `LICENSE` for details.