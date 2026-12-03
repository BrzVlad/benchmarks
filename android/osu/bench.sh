#!/usr/bin/env bash
# Builds the APK (see config.sh for local runtime/android builds) and runs the benchmark on the connected device.
# Usage: ./bench.sh [label]
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
"$here/build.sh"
"$here/run.sh" "$@"
