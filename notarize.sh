#!/bin/bash
# Separate, explicit Developer ID distribution route. Never builds or installs.
# See docs/DISTRIBUTION.md. Default: stage/sign only; no Apple submission.
set -euo pipefail
exec python3 "$(dirname "$0")/scripts/developer_id_distribution.py" "$@"
