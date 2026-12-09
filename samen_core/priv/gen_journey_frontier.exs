# The frontier of the generated app's signed-in journey (`gen_app_journey.exs`): how far each strand passes today.
#
# Per strand, the FIRST step that fails and the text its failure must contain, or `{:blocked_by, step}` when another
# strand's step stands in front of the whole strand, or `:complete` when every step passes. The journey run fails if a
# step before the frontier fails, if the frontier step passes (move the frontier forward), or if the frontier step
# fails for another reason. Steps after the frontier are listed as "not yet reachable". `JOURNEY_STRICT=1` ignores
# this file. A change may only move a frontier forward (`samen_core/test/meta/gen_journey_ratchet_test.exs`); delete
# this file when every strand is complete.
%{
  tenant: {:t6, "POST /login -> 302 location \"/\": the person is sent to the developer home, not to a page of their own"},
  operator: {:o1, "the app has no operator bootstrap command"},
  crawl: {:blocked_by, :t7},
  record: {:r1, "no record screen is mounted: GET /records -> 404"}
}
