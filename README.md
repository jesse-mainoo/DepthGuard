# DepthGuard

DepthGuard is a Stacks smart contract that profiles liquidity-provider (LP) behavior across concentrated-liquidity pools. It tracks range management decisions, impermanent-loss tolerance, and capital stability, then computes a composite reputation score and assigns each LP a tier. The score is calculated from four weighted sub-scores and is updated whenever an LP interacts with the contract.

---

## Table of Contents

- [Features](#features)
- [Scoring Model](#scoring-model)
- [Tier System](#tier-system)
- [Contract Architecture](#contract-architecture)
- [Contract Functions](#contract-functions)
  - [Admin Functions](#admin-functions)
  - [LP Registration](#lp-registration)
  - [Position Management](#position-management)
  - [Data Submission](#data-submission)
  - [Read-Only Functions](#read-only-functions)
- [Error Codes](#error-codes)
- [Constants Reference](#constants-reference)
- [Installation](#installation)
- [Testing](#testing)
- [Deployment](#deployment)

---

## Features

- **LP Profiling** - Tracks every registered liquidity provider from first deposit through position lifecycle.
- **Concentrated Liquidity Range Tracking** - Records in-range and out-of-range block counts at both position and LP aggregate levels.
- **Impermanent Loss Events** - Logs discrete IL events with before/after capital, price deviation, and basis-point impact.
- **Capital Snapshots** - Stores periodic capital snapshots to support stability analysis and drawdown calculation.
- **Per-Pair Statistics** - Maintains separate range efficiency and IL stats for each trading pair an LP participates in.
- **Composite Scoring** - Derives a 0-10000 basis-point score from four weighted dimensions: range efficiency, IL tolerance, capital stability, and activity.
- **Tier Classification** - Maps composite scores to five named tiers: unranked, bronze, silver, gold, and platinum.
- **Score Simulation** - Read-only function allows off-chain score simulation without modifying state.
- **Evaluator Role** - Owner can approve trusted off-chain evaluators to submit range and IL data on behalf of LPs.
- **Cooldown Enforcement** - Prevents spam by requiring a 144-block gap between position-altering actions per LP.
- **Pause Mechanism** - Owner can halt all state-changing operations in an emergency.
- **Position Ring Buffer** - Supports up to 50 concurrent positions per LP using a ring-buffer index.

---

## Scoring Model

The composite score is expressed in basis points (0-10000) and is computed as the weighted sum of four sub-scores.

| Dimension | Weight | Description |
|---|---|---|
| Range Efficiency | 30% | Ratio of in-range blocks to total blocks, plus a tightness bonus for narrow ranges |
| IL Tolerance | 25% | Penalizes high average IL and frequent IL events relative to total positions opened |
| Capital Stability | 25% | Penalizes large drawdowns from peak capital and high withdrawal ratios |
| Activity | 20% | Rewards active management through rebalancing, position frequency, and recent interaction |

### Range Efficiency Sub-Score

```
in-range-ratio = (in-range-blocks / total-blocks) * 10000
tightness-bonus = min((2000 * 1000) / range-width-in-ticks, 2000)
range-score = min(in-range-ratio + tightness-bonus, 10000)
```

### IL Tolerance Sub-Score

```
avg-il = total-il-absorbed-bp / il-event-count
il-penalty = min((avg-il / 100) * 500, 10000)
freq-ratio = (il-event-count / lifetime-positions) * 10000
freq-penalty = min(freq-ratio / 10, 3000)
il-score = 10000 - (il-penalty + freq-penalty)
```

### Capital Stability Sub-Score

```
drawdown = ((peak - min) / peak) * 10000
withdrawal-penalty = (total-withdrawn / total-deployed) * 10000
combined-penalty = min((drawdown / 2) + (withdrawal-penalty / 4), 10000)
stability-score = 10000 - combined-penalty
```

### Activity Sub-Score

```
tenure = current-block - registered-at-block
recency-penalty = 0 if inactive < STABILITY-WINDOW-BLOCKS, else capped at 5000
rebalance-bonus = min(rebalance-count * 200, 3000)
position-bonus = min((lifetime-positions * 1000) / (tenure / 100), 2000)
activity-score = max(rebalance-bonus + position-bonus - recency-penalty, 0)
```

---

## Tier System

| Tier | Minimum Composite Score |
|---|---|
| unranked | 0 |
| bronze | 2000 |
| silver | 4000 |
| gold | 6000 |
| platinum | 8000 |

---

## Contract Architecture

### Data Maps

| Map | Key | Purpose |
|---|---|---|
| `lp-profiles` | `{ lp: principal }` | Core LP identity and aggregate statistics |
| `lp-positions` | `{ position-id: uint }` | Individual concentrated-liquidity position records |
| `lp-position-index` | `{ lp: principal, slot: uint }` | Ring-buffer index mapping LP to position IDs |
| `il-events` | `{ event-id: uint }` | Discrete impermanent-loss event log |
| `capital-snapshots` | `{ lp: principal, snapshot-id: uint }` | Time-series capital snapshots |
| `lp-snapshot-counter` | `{ lp: principal }` | Running count of snapshots per LP |
| `pair-lp-stats` | `{ lp: principal, pair-id: uint }` | Per-pair range and IL statistics |
| `approved-evaluators` | `{ evaluator: principal }` | Authorized data submitters |

### Data Variables

| Variable | Type | Purpose |
|---|---|---|
| `contract-paused` | bool | Emergency pause flag |
| `total-lps-registered` | uint | Global count of registered LPs |
| `total-positions-opened` | uint | Global position counter and ID source |
| `total-positions-closed` | uint | Count of all closed positions |
| `global-il-events` | uint | Total IL events recorded globally |
| `il-event-counter` | uint | Monotonic IL event ID generator |

---

## Contract Functions

### Admin Functions

#### `set-paused`

```clarity
(define-public (set-paused (paused bool)))
```

Pauses or unpauses the entire contract. When paused, all state-changing functions revert with `ERR-PAUSED`.

| Parameter | Type | Description |
|---|---|---|
| `paused` | bool | `true` to pause, `false` to resume |

- Caller: Contract owner only
- Returns: `(ok bool)`

---

#### `approve-evaluator`

```clarity
(define-public (approve-evaluator (evaluator principal)))
```

Grants the evaluator role to a principal. Approved evaluators may call `record-range-data` and `record-il-event` on behalf of any registered LP.

| Parameter | Type | Description |
|---|---|---|
| `evaluator` | principal | Address to grant evaluator access |

- Caller: Contract owner only
- Returns: `(ok true)`

---

#### `revoke-evaluator`

```clarity
(define-public (revoke-evaluator (evaluator principal)))
```

Revokes the evaluator role from a principal.

| Parameter | Type | Description |
|---|---|---|
| `evaluator` | principal | Address to remove evaluator access from |

- Caller: Contract owner only
- Returns: `(ok true)`

---

### LP Registration

#### `register-lp`

```clarity
(define-public (register-lp))
```

Registers the transaction sender as a tracked liquidity provider. Creates an `lp-profiles` entry with all counters initialized to zero and tier set to `"unranked"`. Each principal may only register once.

- Caller: Any unregistered principal
- Returns: `(ok true)`
- Errors: `ERR-PAUSED`, `ERR-ALREADY-REGISTERED`

---

#### `deactivate-lp`

```clarity
(define-public (deactivate-lp))
```

Sets the caller's `is-active` flag to `false`. The profile record is retained and scores remain queryable; only the active flag changes.

- Caller: Any registered LP
- Returns: `(ok true)`
- Errors: `ERR-PAUSED`, `ERR-NOT-REGISTERED`

---

### Position Management

#### `open-position`

```clarity
(define-public (open-position
  (pair-id uint)
  (lower-tick int)
  (upper-tick int)
  (capital-amount uint)
  (notes (string-ascii 64))))
```

Opens a new concentrated-liquidity position for the caller. Validates range ordering, enforces the maximum range width, minimum capital amount, maximum concurrent positions, and the 144-block cooldown since the last action. Returns the new position ID.

| Parameter | Type | Description |
|---|---|---|
| `pair-id` | uint | Identifier of the token pair |
| `lower-tick` | int | Lower bound of the price range (must be less than `upper-tick`) |
| `upper-tick` | int | Upper bound of the price range |
| `capital-amount` | uint | Capital committed in micro-units (minimum 1000) |
| `notes` | string-ascii 64 | Optional free-text annotation stored with the position |

- Caller: Any registered LP
- Returns: `(ok uint)` - the newly created position ID
- Errors: `ERR-PAUSED`, `ERR-NOT-REGISTERED`, `ERR-INVALID-RANGE`, `ERR-INVALID-AMOUNT`, `ERR-MAX-POSITIONS`, `ERR-COOLDOWN-ACTIVE`

---

#### `close-position`

```clarity
(define-public (close-position
  (position-id uint)
  (final-capital uint)
  (il-basis-points uint)))
```

Closes an open position owned by the caller. Records the final capital value, the IL incurred over the position lifetime, updates LP aggregate stats, takes a capital snapshot, and triggers a composite score refresh.

| Parameter | Type | Description |
|---|---|---|
| `position-id` | uint | ID of the position to close |
| `final-capital` | uint | Actual capital remaining at close (micro-units) |
| `il-basis-points` | uint | Total impermanent loss for this position in basis points (0-10000) |

- Caller: Position owner (registered LP)
- Returns: `(ok uint)` - updated composite score
- Errors: `ERR-PAUSED`, `ERR-NOT-REGISTERED`, `ERR-POSITION-NOT-FOUND`, `ERR-NOT-AUTHORIZED`, `ERR-POSITION-CLOSED`, `ERR-INVALID-PARAM`

---

#### `rebalance-position`

```clarity
(define-public (rebalance-position
  (position-id uint)
  (new-lower-tick int)
  (new-upper-tick int)
  (new-capital uint)))
```

Adjusts the price range and capital allocation of an existing open position. The cooldown is enforced. Increments the rebalance counter at both the position and LP levels and triggers a score refresh.

| Parameter | Type | Description |
|---|---|---|
| `position-id` | uint | ID of the position to rebalance |
| `new-lower-tick` | int | New lower price tick |
| `new-upper-tick` | int | New upper price tick |
| `new-capital` | uint | New capital allocation in micro-units (minimum 1000) |

- Caller: Position owner (registered LP)
- Returns: `(ok uint)` - updated composite score
- Errors: `ERR-PAUSED`, `ERR-NOT-REGISTERED`, `ERR-POSITION-NOT-FOUND`, `ERR-NOT-AUTHORIZED`, `ERR-POSITION-CLOSED`, `ERR-INVALID-RANGE`, `ERR-INVALID-AMOUNT`, `ERR-COOLDOWN-ACTIVE`

---

### Data Submission

These functions are restricted to the contract owner and approved evaluators. They allow trusted off-chain indexers or oracle systems to push on-chain performance data.

#### `record-range-data`

```clarity
(define-public (record-range-data
  (lp principal)
  (position-id uint)
  (in-range-delta uint)
  (out-of-range-delta uint)))
```

Increments in-range and out-of-range block counters for a position and the LP aggregate. Also updates per-pair stats, including the tightest successful range width observed.

| Parameter | Type | Description |
|---|---|---|
| `lp` | principal | The LP whose data is being updated |
| `position-id` | uint | Position to update range data for |
| `in-range-delta` | uint | Number of additional in-range blocks to credit |
| `out-of-range-delta` | uint | Number of additional out-of-range blocks to credit |

- Caller: Contract owner or approved evaluator
- Returns: `(ok true)`
- Errors: `ERR-PAUSED`, `ERR-NOT-AUTHORIZED`, `ERR-NOT-REGISTERED`, `ERR-POSITION-NOT-FOUND`, `ERR-POSITION-CLOSED`

---

#### `record-il-event`

```clarity
(define-public (record-il-event
  (lp principal)
  (position-id uint)
  (il-basis-points uint)
  (capital-before uint)
  (capital-after uint)
  (price-deviation uint)))
```

Appends a discrete IL event to the `il-events` log. Updates position capital extremes, increments LP IL counters, and triggers a composite score refresh.

| Parameter | Type | Description |
|---|---|---|
| `lp` | principal | The LP experiencing the IL event |
| `position-id` | uint | The affected position |
| `il-basis-points` | uint | Magnitude of IL in basis points (0-10000) |
| `capital-before` | uint | Capital value immediately before the IL event |
| `capital-after` | uint | Capital value immediately after the IL event |
| `price-deviation` | uint | Price movement from entry price in basis points |

- Caller: Contract owner or approved evaluator
- Returns: `(ok { event-id: uint, new-score: uint })`
- Errors: `ERR-PAUSED`, `ERR-NOT-AUTHORIZED`, `ERR-NOT-REGISTERED`, `ERR-INVALID-PARAM`, `ERR-POSITION-NOT-FOUND`, `ERR-POSITION-CLOSED`

---

#### `refresh-score`

```clarity
(define-public (refresh-score (lp principal)))
```

Triggers a recomputation of the composite score and tier for any registered LP without requiring other state changes. Useful for refreshing stale scores when market conditions change.

| Parameter | Type | Description |
|---|---|---|
| `lp` | principal | The LP whose score should be refreshed |

- Caller: Any principal (not restricted)
- Returns: `(ok uint)` - refreshed composite score
- Errors: `ERR-PAUSED`, `ERR-NOT-REGISTERED`

---

### Read-Only Functions

#### `get-lp-profile`

```clarity
(define-read-only (get-lp-profile (lp principal)))
```

Returns the full LP profile record, or `none` if the LP is not registered.

---

#### `get-position`

```clarity
(define-read-only (get-position (position-id uint)))
```

Returns a single position record by ID, or `none` if not found.

---

#### `get-il-event`

```clarity
(define-read-only (get-il-event (event-id uint)))
```

Returns a single IL event record by ID, or `none` if not found.

---

#### `get-pair-stats`

```clarity
(define-read-only (get-pair-stats (lp principal) (pair-id uint)))
```

Returns per-pair statistics for a given LP, including total positions, in-range blocks, total blocks, best (narrowest) range width, and average IL basis points.

---

#### `get-capital-snapshot`

```clarity
(define-read-only (get-capital-snapshot (lp principal) (snapshot-id uint)))
```

Returns a capital snapshot by LP and snapshot index.

---

#### `get-lp-snapshot-count`

```clarity
(define-read-only (get-lp-snapshot-count (lp principal)))
```

Returns the total number of capital snapshots recorded for an LP.

---

#### `get-position-in-slot`

```clarity
(define-read-only (get-position-in-slot (lp principal) (slot uint)))
```

Returns the position ID stored at a specific ring-buffer slot for an LP (slots 0-49).

---

#### `get-lp-composite-score`

```clarity
(define-read-only (get-lp-composite-score (lp principal)))
```

Returns `(some uint)` with the LP's current composite score, or `none` if not registered.

---

#### `get-lp-tier`

```clarity
(define-read-only (get-lp-tier (lp principal)))
```

Returns `(some (string-ascii 10))` with the LP's current tier label, or `none` if not registered.

---

#### `get-global-stats`

```clarity
(define-read-only (get-global-stats))
```

Returns a tuple containing global counters: total LPs registered, total positions opened and closed, global IL event counts, contract paused state, and current block height.

---

#### `get-range-efficiency`

```clarity
(define-read-only (get-range-efficiency (lp principal)))
```

Returns `(some {...})` with in-range blocks, out-of-range blocks, total blocks, and efficiency in basis points for an LP's entire history.

---

#### `get-il-summary`

```clarity
(define-read-only (get-il-summary (lp principal)))
```

Returns `(some {...})` with IL event count, cumulative IL in basis points, average IL per event, and lifetime position count.

---

#### `is-lp-registered`

```clarity
(define-read-only (is-lp-registered (lp principal)))
```

Returns `true` if the given principal has a registered LP profile, `false` otherwise.

---

#### `is-evaluator-approved`

```clarity
(define-read-only (is-evaluator-approved (evaluator principal)))
```

Returns `true` if the given principal currently holds the evaluator role.

---

#### `simulate-score`

```clarity
(define-read-only (simulate-score
  (in-range-blocks uint)
  (out-of-range-blocks uint)
  (il-event-count uint)
  (total-il-bp uint)
  (lifetime-positions uint)
  (peak-capital uint)
  (withdrawn uint)
  (last-active uint)
  (registered-at uint)
  (rebalances uint)))
```

Computes and returns all four sub-scores and the composite score for arbitrary input parameters without reading or writing any contract state. Intended for front-end previews, simulation tools, and off-chain analytics.

Returns a tuple:

```
{
  range-score:     uint,
  il-score:        uint,
  stability-score: uint,
  activity-score:  uint,
  composite-score: uint,
  tier:            (string-ascii 10)
}
```

---

## Error Codes

| Constant | Code | Trigger Condition |
|---|---|---|
| `ERR-NOT-AUTHORIZED` | u1000 | Caller lacks permission for the operation |
| `ERR-ALREADY-REGISTERED` | u1001 | LP attempts to register a second time |
| `ERR-NOT-REGISTERED` | u1002 | LP is not registered |
| `ERR-INVALID-RANGE` | u1003 | Tick ordering violated or range exceeds maximum width |
| `ERR-INVALID-AMOUNT` | u1004 | Capital below the minimum threshold |
| `ERR-POSITION-NOT-FOUND` | u1005 | Position ID does not exist |
| `ERR-POSITION-CLOSED` | u1006 | Operation attempted on an already-closed position |
| `ERR-POSITION-ACTIVE` | u1007 | Operation requires position to be closed |
| `ERR-INVALID-PARAM` | u1008 | A parameter value falls outside an acceptable range |
| `ERR-SCORE-OVERFLOW` | u1009 | Score computation would exceed maximum |
| `ERR-PAUSED` | u1010 | Contract is currently paused |
| `ERR-COOLDOWN-ACTIVE` | u1011 | Insufficient blocks elapsed since last action |
| `ERR-MAX-POSITIONS` | u1012 | LP has reached the 50-position concurrent limit |

---

## Constants Reference

| Constant | Value | Description |
|---|---|---|
| `WEIGHT-RANGE-EFFICIENCY` | 3000 bp | Range efficiency scoring weight (30%) |
| `WEIGHT-IL-TOLERANCE` | 2500 bp | IL tolerance scoring weight (25%) |
| `WEIGHT-CAPITAL-STABILITY` | 2500 bp | Capital stability scoring weight (25%) |
| `WEIGHT-ACTIVITY` | 2000 bp | Activity scoring weight (20%) |
| `MAX-POSITIONS-PER-LP` | 50 | Maximum concurrent open positions |
| `COOLDOWN-BLOCKS` | 144 | Blocks required between state-changing actions (~1 day) |
| `SCORE-PRECISION` | 10000 | Basis point denominator for all scores |
| `MAX-RANGE-WIDTH` | 1000000 | Maximum tick distance between lower and upper bounds |
| `MIN-CAPITAL-AMOUNT` | 1000 | Minimum capital in micro-units |
| `STABILITY-WINDOW-BLOCKS` | 1008 | Inactivity grace window before penalty (~1 week) |
| `TIER-BRONZE-MIN` | 2000 | Bronze tier minimum composite score |
| `TIER-SILVER-MIN` | 4000 | Silver tier minimum composite score |
| `TIER-GOLD-MIN` | 6000 | Gold tier minimum composite score |
| `TIER-PLATINUM-MIN` | 8000 | Platinum tier minimum composite score |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) version 2.0 or later
- [Node.js](https://nodejs.org/) 18 or later (for off-chain tooling)
- [Stacks CLI](https://github.com/hirosystems/stacks.js) (optional, for manual deployments)

### Clone and Initialize

```bash
git clone https://github.com/your-org/depth-guard
cd depth-guard
clarinet check
```

### Project Structure

```
depth-guard/
  contracts/
    depth-guard.clar
  tests/
    depth-guard_test.ts
  Clarinet.toml
  README.md
```

### Clarinet.toml

Add the contract to your `Clarinet.toml` if not already present:

```toml
[project]
name = "depth-guard"
authors = []

[contracts.depth-guard]
path = "contracts/depth-guard.clar"
```

---

## Testing

Run the full test suite with Clarinet:

```bash
clarinet test
```

Run a specific test file:

```bash
clarinet test tests/depth-guard_test.ts
```

Launch the interactive console to call functions manually:

```bash
clarinet console
```

Example console session:

```clarity
;; Register an LP
(contract-call? .depth-guard register-lp)

;; Open a position on pair 1 with a 200-tick range and 50000 micro-units
(contract-call? .depth-guard open-position u1 -100 100 u50000 "initial position")

;; Check your profile
(contract-call? .depth-guard get-lp-profile tx-sender)

;; Simulate a score off-chain
(contract-call? .depth-guard simulate-score
  u500 u100 u1 u200 u3 u50000 u5000 u100 u1 u2)
```

---

## Deployment

### Testnet

1. Configure your testnet account in `Clarinet.toml` or set up a `.env` file with your mnemonic.

2. Deploy using the Stacks CLI:

```bash
stx deploy_contract depth-guard contracts/depth-guard.clar \
  --testnet \
  --fee 2000 \
  --nonce <your-nonce> \
  --privateKey <your-private-key>
```

3. Verify the deployment in the [Hiro Explorer (testnet)](https://explorer.hiro.so/?chain=testnet) by searching for your principal or the contract address.

### Mainnet

1. Ensure the contract has been audited and thoroughly tested on testnet.

2. Deploy using the Stacks CLI targeting mainnet:

```bash
stx deploy_contract depth-guard contracts/depth-guard.clar \
  --mainnet \
  --fee 10000 \
  --nonce <your-nonce> \
  --privateKey <your-private-key>
```

3. After deployment, verify deployment and confirm the contract owner address matches the intended deployer by calling:

```clarity
(contract-call? '<your-contract-address>.depth-guard get-global-stats)
```

### Post-Deployment Steps

1. **Approve evaluators** - Grant trusted off-chain indexers or oracle principals the evaluator role:

```clarity
(contract-call? '<contract-address>.depth-guard approve-evaluator '<evaluator-address>)
```

2. **Verify pause state** - Confirm the contract is not paused before directing LPs to register:

```clarity
(contract-call? '<contract-address>.depth-guard get-global-stats)
```

3. **Monitor global stats** - Periodically query `get-global-stats` to track LP registration, position activity, and IL event volume across the protocol.