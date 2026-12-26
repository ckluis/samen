#!/usr/bin/env bash
# scripts/scale_report.sh: what every page, scan and job of driftwood costs when one organisation is large.
#
# It makes a scratch database, fills it (scripts/scale/seed.exs: one organisation with SIZE contacts and the rest in proportion, 200 small
# ones, 2,000 accounts of the operator), opens everything once (scripts/scale/visit.exs) and prints one line for each: time, queries, rows
# read, and the large tables read from end to end. The database and its key store are removed at the end, also after an error.
#
# Usage: scripts/scale_report.sh [--size 200000] [--only REGEX] [--detail FILE] [--keep]
#   --only    visit only the pages and jobs whose name matches
#   --detail  write the slowest statements of each to FILE
#   --keep    leave the database, and say its name; DROP it yourself
# Needs Postgres with pgvector, about 2 GB of disk at the default size, and 5 minutes. It is not a step of `scripts/ci`: it reports, it
# does not judge. The rules it leads to are tests that count statements and rows.
set -euo pipefail

size=200000 keep=0 only="" detail=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --size) size="$2"; shift 2 ;;
    --only) only="$2"; shift 2 ;;
    --detail) detail="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"; shift 2 ;;
    --keep) keep=1; shift ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done
[[ "$size" =~ ^[0-9]+$ && "$size" -ge 1000 ]] || { echo "--size is a number of at least 1000" >&2; exit 2; }

cd "$(dirname "${BASH_SOURCE[0]}")/../driftwood"
export MIX_ENV=test SAMEN_TEST_DB_SUFFIX="_scale$$" SCALE_SIZE="$size"
[[ -z "$only" ]] || export SCALE_ONLY="$only"
[[ -z "$detail" ]] || export SCALE_DETAIL="$detail"
SCALE_KMS="$(mktemp -d)"
export SCALE_KMS
log="$SCALE_KMS.log"

finish() {
  status=$?
  if [[ $keep -eq 1 ]]; then
    echo "kept: database driftwood_test$SAMEN_TEST_DB_SUFFIX, key store $SCALE_KMS" >&2
  else
    mix ecto.drop --quiet --force >/dev/null 2>&1 || echo "could not drop driftwood_test$SAMEN_TEST_DB_SUFFIX" >&2
    rm -rf "$SCALE_KMS"
  fi
  [[ $status -eq 0 ]] && rm -f "$log" || echo "failed; the log is $log" >&2
}
trap finish EXIT

{ mix compile && mix ecto.create --quiet && mix ecto.migrate --quiet; } >"$log" 2>&1
mix run --no-start ../scripts/scale/run.exs 2>>"$log"
