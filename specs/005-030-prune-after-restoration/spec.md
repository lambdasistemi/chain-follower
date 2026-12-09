# Feature Specification: Pruning cost after a long restoration

**Feature Branch**: `fix/prune-after-restoration`
**Created**: 2026-12-09
**Status**: Draft
**Input**: lambdasistemi/chain-follower#30

## User Scenarios & Testing

### User Story 1 - Following stays fast after a long restoration (Priority: P1)

A consumer restores millions of blocks, crosses into the stability window and follows. Each followed block costs the
same whether the restoration before it was long or short.

**Why this priority**: a mainnet consumer that restored 14.3M blocks follows at about 0.07 blocks/s, so it never
catches the tip; the same consumer started a few hundred blocks before the window follows at hundreds of blocks per
second.

**Independent Test**: on a RocksDB-backed rollback column, restore many blocks, cross into the window, follow more
than `k + 1` blocks and time the last ones; repeat after a short restoration; compare.

**Acceptance Scenarios**:

1. **Given** a column that held one restoration point per restored block, all deleted at the transition, **When** more
   than `k + 1` blocks are followed, **Then** the time per followed block is within a small constant factor of the
   time after a short restoration.
2. **Given** any sequence of stored points, **When** `pruneExcess` runs with a count and a maximum, **Then** it deletes
   the same points and returns the same number as before this change: the oldest ones above the maximum.

## Requirements

- **Same pruning result**: which points `pruneExcess` deletes and the number it returns do not change.
- **Cost independent of deleted points**: the work of `pruneExcess` does not grow with the number of deleted keys
  older than the oldest kept point.
- **Same interface**: no exported signature, type or constructor changes.

## Design references

- Lean: `lean/ChainFollower/Pruning.lean` (pruning over an abstract list of points). The change is below that model:
  the abstract result is unchanged; the model does not represent deleted keys of the store.
- #12 (pruneExcess verification), #20 (restoration checkpoint), #18 (restoration to following transition).

## Limits

- The restoration still writes one point per block and the transition still deletes them in one transaction; this
  change does not alter that.
- The cost test uses RocksDB, whose deleted keys stay in the store until compaction; the in-memory backend used by the
  other tests has no such keys.
