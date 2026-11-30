#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ -x ./HealthMiDiagnostic ]]; then
    exec ./HealthMiDiagnostic "$@"
fi
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
python3 build.py "$work/HealthMiDiagnostic"
"$work/HealthMiDiagnostic" "$@"
