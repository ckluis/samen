#!/usr/bin/env bash
# scripts/sabotage reanchor <n…> / reauthor <n…> (as `--reauthor`) — see scripts/sabotage_reanchor.py. `exec` on the first command line.
exec python3 -I "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/sabotage_reanchor.py" "$@"
