#!/usr/bin/env bash
# Benchmarks Bazel binaries A-D (see README.md) on one runner.
#
# Usage: bench.sh BINDIR WORKSPACE OUTDIR SHARD ROUNDS
#   BINDIR     contains A/bazel[.exe] .. D/bazel[.exe]
#   WORKSPACE  the workload checkout (protobuf)
#   OUTDIR     receives results.tsv, logs and profiles
#   SHARD      index of this job, used to rotate the binary order
#   ROUNDS     rounds to run; a round runs every scenario once per binary
#
# Every measured build uses a fresh output base and a fresh server. A local
# bazel-remote (BAZEL_REMOTE, listening on 127.0.0.1:9092) serves as the remote
# cache. Scenarios:
#   hits     remote cache with every action cached
#   partial  remote cache with about half of the C++ compiles salted, so they
#            run locally (with their dependents) while the rest are cache hits
#   local    no remote cache, everything runs locally
#   cold     remote cache with every action salted, so every action is a miss
#            that runs locally and is uploaded
set -u

BINDIR=$1 WS=$2 OUT=$3 SHARD=$4 ROUNDS=$5
# A path that the native Python on Windows understands too.
HERE=$(cd "$(dirname "$0")" && { pwd -W 2>/dev/null || pwd; })
VARIANTS=(A B C D)
SCENARIOS=(hits partial local cold)
TARGETS=(//:protobuf //java/core:core //java/util:util)
# Selects C++ sources whose basename starts with a-l (target and exec
# configuration), about half of the compile actions, spread over the graph.
PARTIAL_REGEX='.*/[a-l][^/]*$'

if [[ "${RUNNER_OS:-}" == Windows ]]; then
  ROOT=${BENCH_ROOT:-C:/b}; EXE=.exe; PY=python
else
  ROOT=${BENCH_ROOT:-$HOME/b}; EXE=; PY=python3
fi
mkdir -p "$OUT/logs" "$OUT/profiles" "$ROOT"
RES=$OUT/results.tsv
[[ -f "$RES" ]] || printf 'os\tshard\tround\tscenario\tvariant\trc\twall_s\telapsed_s\tcritical_s\tmerkle_s\tmerkle_n\tlookup_s\tlookup_n\texec_phase_s\tprocesses\n' > "$RES"

COMMON=(
  --color=no --curses=no --noshow_progress
  # Keep every profile event; the slim profile merges short ones.
  --noslim_profile
  --repository_cache="$ROOT/repo"
  --java_runtime_version=remotejdk_21 --tool_java_runtime_version=remotejdk_21
  # At v37.0 the protoc version check expects "37.0-dev" and fails against the protoc it builds.
  --@com_google_protobuf//bazel/flags:allow_nonstandard_protoc=true
)
REMOTE=(--remote_cache=grpc://127.0.0.1:9092)
SEQ=0

bz() {
  local v=$1 ob=$2; shift 2
  "$BINDIR/$v/bazel$EXE" --nohome_rc --nosystem_rc --output_user_root="$ROOT/u" \
    --output_base="$ob" "$@"
}

# run ROUND SCENARIO VARIANT: one measured build on a fresh output base.
run() {
  local r=$1 s=$2 v=$3
  SEQ=$((SEQ + 1))
  local id="${SHARD}_${r}_${s}_${v}"
  local salt="${id}_${SEQ}_${RANDOM}${RANDOM}"
  local ob="$ROOT/ob$SEQ" log="$OUT/logs/$id.log" prof="$OUT/profiles/$id.json.gz"
  local flags=()
  case $s in
    hits|warm) flags=("${REMOTE[@]}") ;;
    partial) flags=("${REMOTE[@]}"
               "--per_file_copt=$PARTIAL_REGEX@-DBENCH_SALT=$salt"
               "--host_per_file_copt=$PARTIAL_REGEX@-DBENCH_SALT=$salt") ;;
    local) flags=() ;;
    # The platform properties are part of the action key but don't change
    # what runs locally, so this makes every action a cache miss.
    cold) flags=("${REMOTE[@]}" "--remote_default_exec_properties=bench_salt=$salt") ;;
  esac
  local t0=$EPOCHREALTIME
  (cd "$WS" && bz "$v" "$ob" build "${COMMON[@]}" "${flags[@]}" --profile="$prof" \
    "${TARGETS[@]}") > "$log" 2>&1
  local rc=$? t1=$EPOCHREALTIME
  local wall elapsed crit procs prof_cols
  wall=$($PY -c "print(f'{$t1 - $t0:.2f}')")
  elapsed=$(grep -a -o 'Elapsed time: [0-9.]*' "$log" | tail -1 | grep -o '[0-9.]*$')
  crit=$(grep -a -o 'Critical Path: [0-9.]*' "$log" | tail -1 | grep -o '[0-9.]*$')
  procs=$(grep -a -m1 ' processes: ' "$log" | sed 's/^INFO: //')
  prof_cols=$($PY -I "$HERE/profsum.py" "$prof" 2>/dev/null || printf '\t\t\t\t')
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${RUNNER_OS:-local}" "$SHARD" "$r" \
    "$s" "$v" "$rc" "$wall" "${elapsed:-}" "${crit:-}" "$prof_cols" "$procs" >> "$RES"
  echo "$(date +%T) shard=$SHARD round=$r $s $v rc=$rc wall=${wall}s crit=${crit:-?}s | $procs"
  (cd "$WS" && bz "$v" "$ob" clean --expunge) > /dev/null 2>&1
  rm -rf "$ob"
  sleep 5
  LAST_LOG=$log
  return "$rc"
}

# Download every external repository into the repository cache before timing
# anything. Parallel jobs get "429 Too Many Requests" from Maven Central, so
# retry with backoff; afterwards the measured builds read checksummed downloads
# from the cache and never touch the network for them.
prefetch() {
  local ob=$ROOT/obfetch i
  for i in 1 2 3 4 5 6; do
    if (cd "$WS" && bz A "$ob" build --nobuild "${COMMON[@]}" "${TARGETS[@]}") > "$OUT/logs/prefetch_$i.log" 2>&1; then
      (cd "$WS" && bz A "$ob" clean --expunge) > /dev/null 2>&1; rm -rf "$ob"
      return 0
    fi
    grep -a '^ERROR' "$OUT/logs/prefetch_$i.log" | head -3
    sleep $((i * 60))
  done
  return 1
}
prefetch || { echo "prefetch failed"; exit 1; }
[[ -n "${BENCH_PREFETCH_ONLY:-}" ]] && exit 0

# Warm-up: extracts each binary's install base, fills the repository cache and,
# with the first binary, the remote cache. The other binaries should then get
# only cache hits, which checks that they share action keys.
# A failing warm-up means the setup is broken, so stop instead of timing failures.
for v in "${VARIANTS[@]}"; do
  run 0 warm "$v" || { grep -a -E '^ERROR|error' "$LAST_LOG" | head -20; exit 1; }
done

for r in $(seq "$ROUNDS"); do
  for si in "${!SCENARIOS[@]}"; do
    # Rotate the binary order by shard, round and scenario so every binary
    # takes every position equally often across jobs.
    off=$(( (SHARD + r + si) % ${#VARIANTS[@]} ))
    for i in "${!VARIANTS[@]}"; do
      run "$r" "${SCENARIOS[$si]}" "${VARIANTS[$(( (i + off) % ${#VARIANTS[@]} ))]}" || true
    done
  done
done
