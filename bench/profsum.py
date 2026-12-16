"""Prints Merkle tree and remote cache lookup totals of a Bazel JSON profile.

Output (tab-separated): merkle_s merkle_n lookup_s lookup_n exec_phase_s
  merkle  "MerkleTreeComputer.buildForSpawn" events, summed over all spawns.
          The event covers the whole wait of the spawn thread for its tree,
          including time queued behind the Merkle tree build pool.
  lookup  "check cache hit" (REMOTE_CACHE_CHECK) events, summed.
  exec_phase_s  from the phase marker that starts execution ("Build artifacts",
          or with Skymeld "Load, analyze dependencies and build artifacts") to
          the "Complete build" marker.
"""

import gzip
import json
import sys


def main(path):
    with gzip.open(path, "rt", encoding="utf-8") as f:
        data = json.load(f)
    events = data["traceEvents"] if isinstance(data, dict) else data
    sums = {"merkle": [0, 0], "lookup": [0, 0]}
    names = {"MerkleTreeComputer.buildForSpawn": "merkle", "check cache hit": "lookup"}
    markers = {}
    for e in events:
        name = e.get("name")
        if e.get("ph") == "X" and name in names:
            s = sums[names[name]]
            s[0] += e.get("dur", 0)
            s[1] += 1
        elif e.get("cat") == "build phase marker":
            markers.setdefault(name, e["ts"])
    start = markers.get("Build artifacts", markers.get("Load, analyze dependencies and build artifacts"))
    end = markers.get("Complete build")
    exec_phase = f"{(end - start) / 1e6:.2f}" if start is not None and end is not None else ""
    print(
        f"{sums['merkle'][0] / 1e6:.2f}\t{sums['merkle'][1]}\t"
        f"{sums['lookup'][0] / 1e6:.2f}\t{sums['lookup'][1]}\t{exec_phase}"
    )


if __name__ == "__main__":
    main(sys.argv[1])
