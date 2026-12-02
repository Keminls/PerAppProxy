#!/usr/bin/env bash
# Convenience wrapper. Requires Xcode (macOS); on Windows just push and let CI build.
set -euo pipefail
cd "$(dirname "$0")"
make package
