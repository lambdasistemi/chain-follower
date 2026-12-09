# Tasks: Pruning cost after a long restoration

## Slice: pruning walks from the newest point

- [x] cost-test: RocksDB test timing followed blocks after a long and a short restoration, failing on the forward walk
- [x] same-result-test: property comparing the points deleted and the number returned with the forward walk
- [x] runner-order-test: RocksDB test that the Runner keeps exactly the newest k + 1 points after each followed block (k = 0, 1, 2)
- [x] prune-from-newest: `pruneExcess` walks from the newest point
