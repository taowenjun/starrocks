# PR 87813 compatibility validation

Target: `1cbdde0552210d05ccc388ae8a090d0137a71943`.
Old schema: `049fbfe04b8573b405188c64874744476dca54b2`.

## Completed evidence

The original full Linux Connector target passed with 117 passed, 4 Hudi/JNI cases skipped, and 0 failures:
https://github.com/taowenjun/starrocks/actions/runs/51222559532
The repository runner excludes S3. That run used the exact PR sources without an overlay.

`WireCompatibility.java` was executed locally using Thrift 0.24.0 generated Java code from the actual old and new PlanNodes schemas, Thrift Java runtime 0.24.0, and JDK 17. Independent child-first class loaders keep the two THdfsScanNode definitions distinct. `wire-inputs.json` records schema and harness hashes. The only schema delta is optional i64 field 33.

Both Binary and Compact protocols passed 14 scenarios and 181 assertions: old-to-new leaves the hint unset, new-to-old skips it while preserving existing fields, and new-to-new preserves presence and i64 values. Unset, positive, zero, negative and large values are included. This is protocol compatibility evidence, not a mixed FE/CN cluster rollout or a new FE query execution test.

To repeat the Java test with complete PR-generated Thrift dependency classes available, generate old and new `THdfsScanNode.java` into separate output directories with Thrift 0.24.0. Compile each against the same unchanged dependency classes and Thrift runtime into `old/classes` and `new/classes`. Compile the harness against that dependency classpath and run `java -cp <harness-and-dependencies> WireCompatibility <validation-root>`. The harness writes `wire-result.json`.

`source-review.json` records the split-lifecycle review and exact source hashes. It is not represented as a runtime regression result.

## Targeted Linux regression candidate

The separate workflow builds the real `connector_hive_test` target and executes only six new `HivePartitionTopNCompatibilityTest` cases. The production `.cpp` files are unchanged. The recorded overlay adds a test friend to HiveDataSource and appends the cases to its existing test translation unit.

Five cases call the real HiveDataSource::get_next and the real HdfsScanner::get_next wrapper using a deterministic in-memory scanner. They cover independent sibling budgets, a fresh child after a parent's exhaustion, underfilled siblings, empty batches and the absence of extra reads after K, and absent/disabled budgets. Budget injection deliberately isolates the production read loop from filesystem setup; it does not claim to exercise the real hint-enabling branch in open.

The sixth case calls the real HiveDataSource::open split-offset path with ORC and Parquet range metadata and checks offsets, length and partition identity. It uses an empty-file early return. It does not read actual ORC/Parquet files and is not a forced-split end-to-end SQL benchmark.

Every targeted test must run, with no skips and no failures. The workflow saves its exact source SHA, overlay patch, build log, GoogleTest XML and parsed result. The local wire evidence is copied under `local-wire` and remains explicitly identified as locally executed.

Pending cases must not be marked complete before the Linux XML is checked. No community PR production code is modified by this validation branch.
