# Plan: Pruning cost after a long restoration

## Cause

`Rollbacks.pruneExcess` opens the column at its first entry and walks forward. After a long restoration the transition
deletes one point per restored block; in RocksDB those keys remain, ordered before every kept point, and every walk
from the first entry steps over all of them.

## Strategy

Walk from the newest point towards older ones: pass the points to keep, then delete the older ones up to the excess.
The walk visits kept points and the deleted ones only, never the deleted keys older than them.

## Constraints

- Same result as the forward walk when the count is the number of committed points and `count - maxKeep` does not
  overflow `Int` (the existing pruning properties stay green unchanged); for a negative maximum the walk deletes at
  most `count` points and never steps past the oldest committed point; for any other count the newest `maxKeep`
  points are still kept.
- No change to exported signatures, `Phase` or the transition. In `Runner.processBlock` only the following step
  changes: it prunes before it stores the new point, because the pruning cursor sees committed points only.
- One slice, one commit series; a new test runs in the existing `nix run .#tests` step.

## Slice

1. Pruning walks from the newest point: a RocksDB test that fails on the forward walk, then the change.
