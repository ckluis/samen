#!/usr/bin/env bash
# scripts/suite_shard.sh — one share of a mix project's test files (ADR-053 §2.8). Run it in the project's directory.
#
#   suite_shard.sh --list        print the project's test files and `SUITE SELECTION: N of N test files selected`
#   suite_shard.sh --shard i/n   run the i-th of n shares: `mix test --warnings-as-errors <files>`, then
#                                `SUITE: PROCESSED k test files`
#
# The files are every `*_test.exs` under test/, sorted bytewise; share i holds file i, i+n, i+2n, … (the round-robin
# `scripts/ci` assumes for `shard_kind = modulo`). So the n shares hold every file once, and `scripts/ci actions verify` adds up
# what the shares processed and compares it with the listed total. Only GitHub Actions divides a suite: everywhere else
# the step runs `mix test` whole.
set -euo pipefail
export LC_ALL=C

usage() { echo "usage: suite_shard.sh --list | --shard i/n (in a mix project's directory)" >&2; exit 2; }
[[ -f mix.exs && -d test ]] || { echo "suite_shard.sh: $PWD is not a mix project with a test/ directory" >&2; exit 2; }

files=()
while IFS= read -r f; do files+=("$f"); done < <(find test -type f -name '*_test.exs' | sort)
[[ ${#files[@]} -gt 0 ]] || { echo "suite_shard.sh: no test file under $PWD/test" >&2; exit 2; }

case "${1:-}" in
  --list)
    [[ $# -eq 1 ]] || usage
    printf '  %s\n' "${files[@]}"
    echo "SUITE SELECTION: ${#files[@]} of ${#files[@]} test files selected" ;;
  --shard)
    [[ $# -eq 2 && "$2" =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]] || usage
    i="${BASH_REMATCH[1]}" n="${BASH_REMATCH[2]}"
    [[ "$i" -le "$n" ]] || usage
    share=()
    for ((k = i - 1; k < ${#files[@]}; k += n)); do share+=("${files[$k]}"); done
    [[ ${#share[@]} -gt 0 ]] || { echo "suite_shard.sh: share $i/$n of ${#files[@]} files is empty" >&2; exit 2; }
    echo "==> share $i/$n: ${#share[@]} of ${#files[@]} test files"
    mix test --warnings-as-errors "${share[@]}"
    echo "SUITE: PROCESSED ${#share[@]} test files" ;;
  *) usage ;;
esac
