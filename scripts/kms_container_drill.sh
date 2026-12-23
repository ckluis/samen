#!/usr/bin/env bash
# scripts/kms_container_drill.sh — the key store commands of the upgrade guide and the deploy runbook, run on Linux.
#
# Generates a `--deploy` app into a private build context (samen_core/priv/gen_kms_drill_app.exs, with a private copy of the
# abbrev registry), builds its Dockerfile and runs the documented commands in containers (scripts/kms_container_drill.py says
# what is checked). Needs a container runtime and fails without one. Leaves no container, volume, image or file behind.
#
# SAMEN_KMS_DRILL_CACHE=<dir> keeps the image's dependency stage between runs (the Actions job caches that directory).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export REPO_ROOT

# asked first: generating the app takes a minute, and without a runtime there is nothing to run
if ! docker info >/dev/null 2>&1; then
  echo "KMS DRILL: FAILED - no container runtime answers (\`docker info\`). Start one (Docker, or \`colima start\`) and run it again; it is never skipped." >&2
  exit 1
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/samen_kms_drill_context.XXXXXX")"
work="$(cd "$work" && pwd -P)"
trap 'rm -rf "$work"' EXIT

# in a subshell: the guard sets and clears traps of its own
(
  # shellcheck source=scripts/gen_probe_guard.sh
  source "$REPO_ROOT/scripts/gen_probe_guard.sh"
  export SAMEN_KMS_DRILL_CONTEXT="$work/context"
  run_gen_probe "priv/gen_kms_drill_app.exs" "key store drill: generate the --deploy app"
)

python3 "$REPO_ROOT/scripts/kms_container_drill.py" "$work/context" "$REPO_ROOT/docs/upgrade/from-v0.1.0.md"
echo "==> key store container drill: PASSED"
