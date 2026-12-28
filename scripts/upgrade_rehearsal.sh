#!/usr/bin/env bash
# scripts/upgrade_rehearsal.sh [first|second] — the upgrade guides, followed on two old apps with data in every table (step D36 of from-v0.1.0.md).
#
#   first   an app as `mix samen.gen.app` of v0.1.0 made it: every step, the production day, the way back, the managed key store
#   second  an app of 2026-12-23 with people, passwords, sessions and workflows: D28 to D70 with no moment without an answer, then from 0.9.0 to this tree by docs/upgrade/from-v0.9.0.md
#
# Both then make Billing and Support one (D80 to D83), a day of its own with the site down, with the way back and forward again.
# The first then moves its labels, contacts, content and conversations into the framework and adds documents (D90 to D93), with no moment without an answer.
#
# Up to here both follow docs/upgrade/from-v0.1.0.md, on the tree of 0.9.0 that guide leads to. The second then follows docs/upgrade/from-v0.9.0.md to this tree.
#
# Works on copies of the trees in a directory of its own, with a Postgres of its own (the server programs and pgvector are needed) and
# the clone's history. Leaves nothing behind. SAMEN_REHEARSAL_KEEP=1 keeps the directory and prints it.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# A release refuses a key directory under /tmp, as it should: where the system's temporary directory is there, work in the home directory.
root="$(cd "${TMPDIR:-/tmp}" && pwd -P)"
case "${root#/private}/" in /tmp/* | /var/tmp/* | /dev/shm/*) root="$HOME/.cache/samen_rehearsal" && mkdir -p "$root" ;; esac
work="$(mktemp -d "$root/samen_rehearsal.XXXXXX")"
work="$(cd "$work" && pwd -P)"
trap '[ "${SAMEN_REHEARSAL_KEEP:-}" = 1 ] && echo "kept: $work" || rm -rf "$work"' EXIT

SAMEN_REHEARSAL_WORK="$work" PYTHONDONTWRITEBYTECODE=1 python3 "$HERE/upgrade_rehearsal/rehearse.py" "$@"
echo "==> upgrade rehearsal${1:+, $1 leg}: PASSED"
