# Benchmark for bazelbuild/bazel#33410

[bazelbuild/bazel#33410](https://github.com/bazelbuild/bazel/pull/33410) runs the Merkle tree
build pool at `Thread.MAX_PRIORITY`. This repository measures it on its own and on top of the other
changes from [bazelbuild/bazel#33407](https://github.com/bazelbuild/bazel/issues/33407), on GitHub
hosted runners: `windows-latest` (where HotSpot maps Java thread priorities to OS priorities) and
`ubuntu-latest` as a control (where HotSpot ignores them). PR and issue numbers below refer to
bazelbuild/bazel.

## Binaries

All four are built from source on each OS by the `build` job, cached by SHA and passed to the
benchmark jobs as artifacts. The commits live in
[TrapsterDK/bazel](https://github.com/TrapsterDK/bazel).

| | commit | contents |
|---|---|---|
| A | `241f456ccc` (`bench-33410-A`) | upstream master at the merge base of #33410 |
| B | `6d0a429212` (`bench-33410-B`) | A + #33410 |
| C | `8bda7a6342` (`bench-33410-C`) | A + #33408 + #33409 + #32679 + #33353 |
| D | `9e09ca5623` (`bench-33410-D`) | C + #33410 |

C contains every change listed in #33407 that isn't in A (#32772 already is), merged with small
conflict resolutions in the last commit of `bench-33410-C`. #33408 and #33409 have since been
closed.

## Workload

protobuf v37.0: `//:protobuf //java/core:core //java/util:util`, about 1,300 actions (C++ compiles
in the target and exec configuration for `protoc`, Java compiles that depend on generated code),
with protobuf's own `.bazelrc` (clang-cl on Windows, with LLVM 22.1.8 installed because the
windows-latest Visual Studio STL rejects the preinstalled LLVM 20). A local
[bazel-remote](https://github.com/buchgr/bazel-remote) v2.6.4 serves as the gRPC remote cache. Upstream refuses to build it for Windows (evicting or replacing open files fails there); the workflow builds it with that guard removed, which is safe here because every key is written once and the cache never evicts.

## Scenarios

Each measured build starts on a fresh output base with a fresh server. After a warm-up build per
binary (which fills the remote cache and the repository cache), every round runs each scenario once
per binary, with the binary order rotated by job, round and scenario.

- `hits`: every action is a remote cache hit.
- `partial`: C++ sources whose basename starts with `a`-`l` get a per-build `-D` salt, so about half
  the compiles (and what depends on their outputs) run locally while the rest are cache hits. This is
  the case #33410 targets.
- `local`: no remote cache. The Merkle tree pool is idle, so this only checks for a regression
  elsewhere.
- `cold`: remote cache with a per-build `--remote_default_exec_properties` salt, so every action is
  a miss that builds Merkle trees for the lookup and the upload while local actions use every core.
  This is where a high-priority pool could starve other work.

Recorded per build (`results.tsv`): wall time, Bazel's elapsed time and critical path, the summed
duration of `MerkleTreeComputer.buildForSpawn` and `check cache hit` profile events, and the
`processes:` line. The `summarize` job reports medians with the interquartile range and wall time
ratios between binaries measured in the same job and round.

## Running

```
gh workflow run bench.yml -R TrapsterDK/bazel-bench-33410 -f shards=6 -f rounds=1
```

`bench/bench.sh` also runs locally: `bench.sh BINDIR WORKSPACE OUTDIR SHARD ROUNDS`, with
`BINDIR/{A,B,C,D}/bazel` and a bazel-remote listening on `127.0.0.1:9092`.
