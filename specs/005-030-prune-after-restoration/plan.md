# Plan: Pruning cost after a long restoration

## Cause

`Rollbacks.pruneExcess` opens the column at its first entry and walks forward. After a long restoration the transition
deletes one point per restored block; in RocksDB those keys remain, ordered before every kept point, and every walk
from the first entry steps over all of them.

## Strategy

Walk from the newest point towards older ones: pass the points to keep, then delete the older ones up to the excess.
The walk visits kept points and the deleted ones only, never the deleted keys older than them.

## Constraints

- Same result as the forward walk for every count and maximum (the existing pruning properties stay green unchanged).
- No change to exported signatures, `Phase`, `Runner.processBlock` or the transition.
- One slice, one commit series; a new test runs in the existing `nix run .#tests` step.

## Slice

1. Pruning walks from the newest point: a RocksDB test that fails on the forward walk, then the change.
