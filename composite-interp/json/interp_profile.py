#!/usr/bin/env python3
"""
Aggregate perf samples by the interpreted .NET method executing at sample time.

The .NET interpreter keeps the current IR instruction pointer in X14 (ARM64).
This script reads perf samples (with X14 captured via --user-regs=x22),
looks up each X14 value in the perfmap to find the interpreted method, and
prints a histogram sorted by sample count.

Usage:
  # Record with X14 capture:
  perf record -g --call-graph fp --user-regs=x22 ./json

  # Inject jitdump symbols (for native IP symbolication):
  perf inject --jit -i perf.data -o perf.data.jitted

  # Aggregate by interpreted method:
  python3 interp_profile.py -i perf.data.jitted
  python3 interp_profile.py -i perf.data.jitted -m /tmp/perf-<pid>.map
"""

import argparse
import bisect
import re
import subprocess
import sys
from collections import defaultdict


def load_perfmap(path):
    """Load a perfmap file and return sorted (start, end, name) entries for interpreter methods."""
    entries = []
    with open(path, "r") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            parts = line.split(None, 2)
            if len(parts) < 3:
                continue
            try:
                addr = int(parts[0], 16)
                size = int(parts[1], 16)
            except ValueError:
                continue
            name = parts[2]
            entries.append((addr, addr + size, name))

    entries.sort(key=lambda e: e[0])
    return entries


def lookup(entries, starts, addr):
    """Binary search for the entry containing addr."""
    idx = bisect.bisect_right(starts, addr) - 1
    if idx >= 0 and entries[idx][0] <= addr < entries[idx][1]:
        return entries[idx][2]
    return None


def find_perfmap_for_perf_data(perf_input):
    """Extract PID from perf data and find the corresponding perfmap."""
    try:
        result = subprocess.run(
            ["perf", "script", "-i", perf_input, "--header-only"],
            capture_output=True, text=True, timeout=10
        )
        # Look for "pid" or extract from the first sample
        for line in result.stdout.splitlines():
            m = re.search(r"pid\s*:\s*(\d+)", line)
            if m:
                return f"/tmp/perf-{m.group(1)}.map"
    except Exception:
        pass

    # Fallback: try to find PID from first sample line
    try:
        result = subprocess.run(
            ["perf", "script", "-i", perf_input, "-F", "pid", "--max-stack", "0"],
            capture_output=True, text=True, timeout=10
        )
        for line in result.stdout.splitlines():
            line = line.strip()
            if line.isdigit():
                return f"/tmp/perf-{line}.map"
    except Exception:
        pass

    return None


def main():
    parser = argparse.ArgumentParser(description="Aggregate perf samples by interpreted .NET method (X14)")
    parser.add_argument("-i", "--input", default="perf.data.jitted",
                        help="perf data file (default: perf.data.jitted)")
    parser.add_argument("-m", "--map", default=None,
                        help="perfmap file path (default: auto-detect from perf data PID)")
    parser.add_argument("--all", action="store_true",
                        help="Show all entries (not just [Interpreter] tagged)")
    parser.add_argument("-n", "--top", type=int, default=0,
                        help="Show only top N methods (0 = all)")
    args = parser.parse_args()

    # Find perfmap
    map_path = args.map
    if map_path is None:
        map_path = find_perfmap_for_perf_data(args.input)
        if map_path is None:
            print("Error: Could not auto-detect perfmap. Use -m /tmp/perf-<pid>.map", file=sys.stderr)
            sys.exit(1)
        print(f"Using perfmap: {map_path}", file=sys.stderr)

    # Load perfmap entries
    all_entries = load_perfmap(map_path)
    if not args.all:
        entries = [(s, e, n) for s, e, n in all_entries if "[Interpreter]" in n]
    else:
        entries = all_entries

    if not entries:
        print("No interpreter entries found in perfmap. Did you build with the LogInterpreterMethod change?",
              file=sys.stderr)
        sys.exit(1)

    starts = [e[0] for e in entries]
    print(f"Loaded {len(entries)} interpreter entries from perfmap", file=sys.stderr)

    # Run perf script to get samples with X14 register
    cmd = [
        "perf", "script", "-i", args.input,
        "-F", "ip,sym,uregs",
    ]
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    counts = defaultdict(int)
    total_samples = 0
    interp_samples = 0
    resolved = 0
    x22_pattern = re.compile(r"x22\s*:\s*(0x[0-9a-fA-F]+)")

    # Each sample is a block of call-stack frames followed by an ABI/register
    # line containing x22.  The first (leaf) frame tells us which native
    # function was executing.  We only want to resolve x22 when the leaf is
    # InterpExecMethod – otherwise x22 holds a stale value from a previous
    # interpreter invocation.
    in_interp = False
    new_sample = True  # next frame line is the leaf of a new sample

    for line in proc.stdout:
        m = x22_pattern.search(line)
        if m:
            total_samples += 1
            if in_interp:
                interp_samples += 1
                x22_val = int(m.group(1), 16)
                method = lookup(entries, starts, x22_val)
                if method:
                    resolved += 1
                    counts[method] += 1
                else:
                    counts["[unknown]"] += 1
            in_interp = False
            new_sample = True
        else:
            stripped = line.strip()
            if stripped and new_sample:
                new_sample = False
                in_interp = "InterpExecMethod" in stripped

    proc.wait()

    if total_samples == 0:
        print("No samples with x22 register found. Did you record with --user-regs=x22?", file=sys.stderr)
        sys.exit(1)

    if interp_samples == 0:
        print("No samples landed inside InterpExecMethod.", file=sys.stderr)
        sys.exit(1)

    # Print histogram sorted by count
    sorted_methods = sorted(counts.items(), key=lambda x: x[1], reverse=True)
    if args.top > 0:
        sorted_methods = sorted_methods[:args.top]

    print(f"\n{'Samples':>8}  {'%':>6}  Method")
    print(f"{'-------':>8}  {'---':>6}  ------")
    for method, count in sorted_methods:
        pct = 100.0 * count / interp_samples
        print(f"{count:>8}  {pct:>5.1f}%  {method}")

    print(f"\nTotal samples: {total_samples}, in InterpExecMethod: {interp_samples} ({100.0 * interp_samples / total_samples:.1f}%), resolved: {resolved} ({100.0 * resolved / interp_samples:.1f}%)")


if __name__ == "__main__":
    main()
