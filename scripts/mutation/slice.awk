# scripts/mutation/slice.awk - the COST-BALANCED slice partition of `scripts/mutate.sh --slice i/n` (the ONE implementation: the
# runner uses it for the nightly watch-list slices and the `--changed` slices of a pull request, and the self-tests drive it directly).
#
# Input: the mutant list (tab-separated, column 1 = target relpath, column 8 = the app its owning tests run in) in its stable order. Variables: i, n (slice i of n, 1-based),
# rates (file: relpath <TAB> seconds per mutant, `#` comments), flat (seconds per mutant for a target with no row), plan (file the
# per-slice estimates are written to, one line, seconds, space-separated), max (optional, seconds: the plan gets a second line, the
# smallest number of slices of which none costs more than that).
# The row `+app` of the rates is paid once for every app a slice has (its build and the first test run).
# Output: the lines of slice i. A mutant costs its target's rate; the n slices are contiguous runs of the input order and the run
# bound is the smallest one at which a greedy fill needs at most n runs, so every mutant lands in exactly one slice, a pure
# function of (list, rates, flat, n) - the same on every machine - and a slice stays within one mutant's cost of the optimum bound.
BEGIN {
  while ((getline l < rates) > 0) { if (l ~ /^[ \t]*(#|$)/) continue; split(l, c, "\t"); r[c[1]] = c[2] + 0 }
  first = ("+app" in r) ? r["+app"] : 0
}
{ line[NR] = $0; w[NR] = ($1 in r) ? r[$1] : flat + 0; app[NR] = $8; tot += w[NR]; if (w[NR] > mx) mx = w[NR]; if (!($8 in apps)) { apps[$8]; tot += first } }
# what mutant k adds to a run for its app (0 when the run has its app already)
function build(run, k) { if ((run, app[k]) in has) return 0; return first }
function runs(b,   k, cur, cnt) {
  cnt = 0; cur = 0; split("", has)
  for (k = 1; k <= NR; k++) { if (cur > 0 && cur + w[k] + build(cnt, k) > b) { cnt++; cur = 0 } cur += w[k] + build(cnt, k); has[cnt, app[k]] }
  return cnt + (cur > 0 ? 1 : 0)
}
END {
  lo = mx + first; hi = tot
  for (it = 0; it < 60; it++) { mid = (lo + hi) / 2; if (runs(mid) <= n) hi = mid; else lo = mid }
  s = 1; cur = 0; split("", has)
  for (k = 1; k <= NR; k++) {
    if (cur > 0 && cur + w[k] + build(s, k) > hi) { s++; cur = 0 }
    c1 = w[k] + build(s, k); has[s, app[k]]; cur += c1; est[s] += c1; sl[k] = s
  }
  for (k = 1; k <= NR; k++) if (sl[k] == i) print line[k]
  out = ""; for (j = 1; j <= n; j++) out = out sprintf("%s%d", j > 1 ? " " : "", est[j] + 0.5)
  print out > plan; if (max + 0 > 0) print runs(max + 0) > plan
}
