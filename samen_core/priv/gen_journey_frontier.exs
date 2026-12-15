# The frontier of the generated app's signed-in journey (`gen_app_journey.exs`): how far each strand passes today.
#
# Per strand, the FIRST step that fails and the text its failure must contain, or `{:blocked_by, step}` when another
# strand's step stands in front of the whole strand, or `:complete` when every step passes. The journey run fails if a
# step before the frontier fails, if the frontier step passes (move the frontier forward), or if the frontier step
# fails for another reason. Steps after the frontier are listed as "not yet reachable". `JOURNEY_STRICT=1` ignores
# A step that cannot run yet because it needs what an earlier step of ANOTHER strand makes (the operator crawl `c3` needs the
# operator person `o1` creates) is declared as that step with the text of its own refusal (`cannot run: needs [:operator] from
# step o1`): the run fails it for that reason and prints the steps after it as "not yet reachable".
# this file. A change may only move a frontier forward (`samen_core/test/meta/gen_journey_ratchet_test.exs`); delete
# this file when every strand is complete.
%{
  tenant: :complete,
  operator: {:o1, "the app has no operator bootstrap command"},
  crawl: {:c3, "cannot run: needs [:operator] from step o1"},
  record: {:r1, "no record screen is mounted: GET /records -> 404"}
}
