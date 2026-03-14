# p2p-lending-circles

**Version:** 1.0.2  
**Language:** Clarity (Stacks blockchain)  
**Summary:** Rotating savings clubs (ajo / esusu / tontine) on Stacks with periodic contributions and per-cycle pot disbursement via predetermined position or competitive bidding.

---

## Table of Contents

- [Overview](#overview)
- [Constants](#constants)
- [Data Structures](#data-structures)
- [Read-Only Functions](#read-only-functions)
- [Public Functions](#public-functions)
  - [Protocol Admin](#protocol-admin)
  - [Circle Lifecycle](#circle-lifecycle)
  - [Contributions](#contributions)
  - [Bidding](#bidding)
  - [Disbursement](#disbursement)
  - [Default Handling](#default-handling)
  - [Refunds](#refunds)
- [Error Codes](#error-codes)
- [Circle State Machine](#circle-state-machine)
- [Disbursement Modes](#disbursement-modes)
- [Fee Model](#fee-model)
- [Security Considerations](#security-considerations)

---

## Overview

`p2p-lending-circles` implements on-chain rotating savings and credit associations (ROSCAs). A group of members each contribute a fixed amount every cycle. Each cycle, one member receives the entire pooled pot. This repeats until every member has received the pot exactly once.

The contract supports two disbursement strategies:

- **Position-based:** the member whose join-order position matches the current cycle number receives the pot automatically after the cycle deadline passes.
- **Bid-based:** members bid a discount rate against the pot; the highest bidder wins a reduced payout, and the discount remainder rolls over into the next cycle's pot, benefiting future recipients.

---

## Constants

| Constant | Value | Description |
|---|---|---|
| `MAX-MEMBERS` | 20 | Maximum members per circle |
| `MAX-PENALTY-RATE` | 2000 (20%) | Maximum late-contribution penalty in basis points |
| `PROTOCOL-FEE-BPS` | 50 (0.5%) | Protocol fee deducted from every disbursement |
| `BASIS-POINTS` | 10000 | Divisor for all rate calculations |
| `MIN-CYCLE-BLOCKS` | 144 | Minimum cycle length (~1 day on Stacks) |
| `MAX-CYCLE-BLOCKS` | 52560 | Maximum cycle length (~1 year on Stacks) |
| `MIN-CONTRIBUTION` | 1,000,000 (1 STX) | Minimum contribution amount in micro-STX |
| `GRACE-PERIOD-BLOCKS` | 72 | Grace window (~12 hours) before a late penalty applies |
| `MAX-BID-RATE` | 5000 (50%) | Maximum discount a bidder may offer |

---

## Data Structures

### `circles`
Keyed by `circle-id`. Stores all configuration and runtime state for a circle.

| Field | Type | Description |
|---|---|---|
| `admin` | principal | Circle creator and administrator |
| `name` | string-ascii 64 | Human-readable circle name |
| `contribution-amount` | uint | Fixed contribution per member per cycle (micro-STX) |
| `cycle-length-blocks` | uint | Duration of each cycle in Stacks blocks |
| `max-members` | uint | Member capacity |
| `member-count` | uint | Current enrolled member count |
| `current-cycle` | uint | Active cycle number (1-indexed) |
| `circle-start-block` | uint | Block height at which the circle started |
| `cycle-start-block` | uint | Block height at which the current cycle started |
| `status` | string-ascii 8 | One of: `open`, `active`, `paused`, `ended` |
| `use-bidding` | bool | Whether bid-based disbursement is enabled |
| `penalty-rate` | uint | Late contribution penalty in basis points |
| `pot-balance` | uint | Current STX held in the pot (micro-STX) |
| `total-disbursed` | uint | Cumulative STX disbursed across all cycles |

### `circle-members`
Keyed by `(circle-id, member)`. Per-member state within a circle.

| Field | Type | Description |
|---|---|---|
| `position` | uint | Join-order position (used for position-based disbursement) |
| `total-contributed` | uint | Lifetime contributions by this member |
| `last-contribution-cycle` | uint | Most recent cycle in which the member contributed |
| `has-received-pot` | bool | Whether the member has already received the pot |
| `is-active` | bool | False if the member has been marked as defaulted |
| `joined-at-block` | uint | Block height at join time |
| `penalty-balance` | uint | Accumulated late penalties paid by this member |
| `missed-cycles` | uint | Number of cycles in which the member defaulted |

### `cycle-contributions`
Keyed by `(circle-id, cycle, member)`. Records each contribution event.

| Field | Type | Description |
|---|---|---|
| `amount` | uint | Contribution amount (excluding penalty) |
| `contributed-at-block` | uint | Block height of the contribution |
| `is-late` | bool | True if contributed after the grace period |

### `cycle-recipients`
Keyed by `(circle-id, cycle)`. Records the disbursement outcome for each cycle.

| Field | Type | Description |
|---|---|---|
| `recipient` | principal | Member who received the pot |
| `amount-received` | uint | Net payout after fee (and discount for bid mode) |
| `received-at-block` | uint | Block height of disbursement |
| `via-bid` | bool | Whether this disbursement was via competitive bidding |
| `bid-rate` | uint | Winning bid rate (0 for position-based) |

### `cycle-bids`
Keyed by `(circle-id, cycle, bidder)`. Stores each member's bid for a cycle.

| Field | Type | Description |
|---|---|---|
| `bid-rate` | uint | Discount rate offered (basis points) |
| `bid-at-block` | uint | Block height of the bid |

### `cycle-bid-winners`
Keyed by `(circle-id, cycle)`. Stores the admin-selected bid winner.

| Field | Type | Description |
|---|---|---|
| `winner` | principal | Winning bidder |
| `winning-rate` | uint | Confirmed winning bid rate |

---

## Read-Only Functions

### `get-circle (circle-id uint)`
Returns the full circle record, or `none` if not found.

### `get-member (circle-id uint) (member principal)`
Returns the member record for the given address within a circle.

### `get-contribution (circle-id uint) (cycle uint) (member principal)`
Returns the contribution record for a specific member in a specific cycle.

### `get-cycle-recipient (circle-id uint) (cycle uint)`
Returns the disbursement record for a completed cycle.

### `get-position-member (circle-id uint) (position uint)`
Returns the principal assigned to a given position.

### `get-bid (circle-id uint) (cycle uint) (bidder principal)`
Returns the bid record for a given bidder in a given cycle.

### `get-bid-winner (circle-id uint) (cycle uint)`
Returns the confirmed bid winner record for a given cycle.

### `get-protocol-stats`
Returns aggregate protocol data: total circles created, total fees collected, pause state, and treasury address.

### `get-cycle-deadline (circle-id uint)`
Returns the block height at which the current cycle ends, or `none` if the circle does not exist.

### `is-contribution-window-open (circle-id uint)`
Returns `true` if the circle is active and the contribution deadline has not yet passed.

### `estimate-pot-payout (circle-id uint)`
Returns a breakdown of the current pot: `{ gross, fee, net }`. Useful for frontends before disbursement.

---

## Public Functions

### Protocol Admin

#### `set-paused (paused bool)`
Pauses or unpauses all protocol activity. Restricted to `CONTRACT-OWNER`.

#### `set-treasury (new-treasury principal)`
Updates the protocol fee collection address. Must be a standard (non-contract) principal. Restricted to `CONTRACT-OWNER`.

#### `collect-protocol-fees`
Transfers all accumulated protocol fees from the contract to the treasury. Restricted to `CONTRACT-OWNER`.

---

### Circle Lifecycle

#### `create-circle (name, contribution-amount, cycle-length-blocks, max-members, use-bidding, penalty-rate)`
Creates a new circle in `open` status. The caller becomes the admin.

Validations:
- Protocol must not be paused.
- `name` must be non-empty.
- `contribution-amount` >= `MIN-CONTRIBUTION`.
- `cycle-length-blocks` between `MIN-CYCLE-BLOCKS` and `MAX-CYCLE-BLOCKS`.
- `max-members` between 2 and `MAX-MEMBERS`.
- `penalty-rate` <= `MAX-PENALTY-RATE`.

Returns the new `circle-id`.

#### `join-circle (circle-id uint)`
Adds the caller to a circle as the next member by position. Circle must be in `open` status and not yet full.

#### `start-circle (circle-id uint)`
Transitions the circle from `open` to `active`, setting cycle 1 and recording the start block. Admin only. Requires at least 2 members.

#### `pause-circle (circle-id uint)`
Pauses an active circle. Admin only. Status changes from `active` to `paused`.

#### `resume-circle (circle-id uint)`
Resumes a paused circle. Admin only. Resets `cycle-start-block` to the current block height so the cycle timer restarts.

---

### Contributions

#### `contribute (circle-id uint)`
Submits the caller's contribution for the current cycle.

- The base contribution is `contribution-amount` STX.
- If the current block height exceeds the grace period (`cycle-start-block + GRACE-PERIOD-BLOCKS`), a late penalty (`penalty-rate` applied to `contribution-amount`) is added.
- Total due = `contribution-amount + late-penalty`.
- The full amount is transferred to the contract.
- A member may only contribute once per cycle.
- Defaulted members (`is-active = false`) cannot contribute.

Returns the total amount transferred.

---

### Bidding

#### `place-bid (circle-id uint) (bid-rate uint)`
Places or replaces a bid for the current cycle. Available only in bidding-enabled circles.

- `bid-rate` must be between 1 and `MAX-BID-RATE` (50%).
- The caller must have already contributed in the current cycle.
- Bids are accepted only within the first half of the cycle (`cycle-start-block + cycle-length-blocks / 2`).
- Members who have already received the pot are ineligible.

#### `select-bid-winner (circle-id uint) (winner principal) (winning-rate uint)`
Admin confirms the winning bidder for the current cycle. The `winning-rate` must exactly match the bid stored on-chain for the given winner. A winner can only be selected once per cycle.

---

### Disbursement

#### `disburse-pot (circle-id uint)`
Position-based disbursement. Callable by anyone after the cycle deadline.

- The recipient is the member at position equal to `current-cycle`.
- Protocol fee is deducted from the pot.
- Net payout is transferred to the recipient.
- The cycle is advanced; if all members have received the pot, the circle status changes to `ended`.

#### `disburse-pot-bid (circle-id uint)`
Bid-based disbursement. Callable by anyone after the cycle deadline, provided a winner has been selected.

- Discount = `pot * winning-rate / BASIS-POINTS`.
- Gross payout = `pot - discount`.
- Protocol fee is deducted from the gross payout.
- Net payout is transferred to the winner.
- The discount remains in the pot as leftover for the next cycle.
- The cycle is then advanced.

---

### Default Handling

#### `mark-default (circle-id uint) (defaulter principal)`
Admin marks a member as defaulted after the grace period has expired with no contribution recorded for the current cycle.

- Sets `is-active` to `false` on the member.
- Increments `missed-cycles`.
- Defaulted members cannot contribute or bid in any subsequent cycle.

---

### Refunds

#### `claim-refund (circle-id uint)`
Allows a member to reclaim their total contributed amount if the circle has ended and they never received the pot (e.g., the circle was paused indefinitely before their turn).

- Circle must be in `ended` status.
- Member must not have previously received the pot.
- Member's `total-contributed` must be greater than zero.
- Sets `has-received-pot` to `true` and zeros out `total-contributed` to prevent double-claims.

---

## Error Codes

| Code | Constant | Description |
|---|---|---|
| u100 | `ERR-NOT-AUTHORIZED` | Caller is not permitted to perform this action |
| u101 | `ERR-CIRCLE-NOT-FOUND` | No circle exists for the given ID |
| u102 | `ERR-ALREADY-MEMBER` | Caller is already a member of this circle |
| u103 | `ERR-NOT-MEMBER` | Caller is not a member of this circle |
| u104 | `ERR-CIRCLE-FULL` | Circle has reached its maximum member capacity |
| u105 | `ERR-INVALID-AMOUNT` | Contribution amount is below the minimum |
| u106 | `ERR-ALREADY-CONTRIBUTED` | Member has already contributed in this cycle |
| u107 | `ERR-CYCLE-NOT-ACTIVE` | Circle is not in an active state |
| u108 | `ERR-INVALID-PARAMS` | One or more parameters failed validation |
| u109 | `ERR-CIRCLE-NOT-OPEN` | Circle is not in `open` status |
| u110 | `ERR-ALREADY-RECEIVED` | Member has already received the pot |
| u111 | `ERR-INSUFFICIENT-POT` | Pot balance is zero or too low |
| u112 | `ERR-PROTOCOL-PAUSED` | The protocol is currently paused |
| u114 | `ERR-BID-TOO-LOW` | Bid rate is zero, exceeds maximum, or does not match stored bid |
| u115 | `ERR-BIDDING-CLOSED` | Bidding window for this cycle has closed |
| u116 | `ERR-NO-WINNER` | No bid winner has been selected for this cycle |
| u118 | `ERR-MEMBER-DEFAULTED` | Member has been marked as defaulted |
| u119 | `ERR-STILL-ACTIVE` | Circle is still active; refunds are not available |
| u120 | `ERR-DEADLINE-NOT-PASSED` | Cycle deadline or grace period has not yet passed |
| u121 | `ERR-ZERO-REFUND` | Member has no contributed balance to refund |

---

## Circle State Machine

```
open  -->  active  -->  ended
            |    ^
            v    |
          paused
```

- `open`: circle is accepting members via `join-circle`.
- `active`: contributions, bids, and disbursements are in progress.
- `paused`: all actions suspended; restorable by the admin.
- `ended`: final state after the last cycle's pot has been disbursed. Refunds become claimable.

---

## Disbursement Modes

### Position-based
Each cycle `N` disburses to the member at position `N` (join order). Disbursement is permissionless and callable by any address after the cycle deadline.

### Bid-based
Members compete by offering to accept a lower payout. The highest `bid-rate` wins. The admin confirms the winner via `select-bid-winner`. The discount is retained in the pot, boosting payouts for non-bidding members in later cycles.

Bidding is open during the first half of each cycle. Contributions must be submitted before a bid can be placed.

---

## Fee Model

A protocol fee of **0.5% (50 basis points)** is deducted from every disbursement before the net amount is sent to the recipient. Fees accumulate in the contract and are collected by the contract owner via `collect-protocol-fees`.

Late contributions incur a penalty defined per circle (`penalty-rate`, max 20%). The penalty amount is added to the pot balance, benefiting the cycle recipient.

---