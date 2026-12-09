# Tasks: Pruning cost after a long restoration

## Slice: pruning walks from the newest point

- [ ] cost-test: RocksDB test timing followed blocks after a long and a short restoration, failing on the forward walk
- [ ] same-result-test: property comparing the points deleted and the number returned with the forward walk
- [ ] prune-from-newest: `pruneExcess` walks from the newest point
