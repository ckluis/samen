# Runbook: the checks that need a real account

These parts of Samen talk to somebody else's service: a restored cloud database and an S3 bucket with Object Lock, AWS KMS, Fly.io, Anthropic, and Stripe.
**None of the steps on this page was run for this repository**, because it has none of these accounts. The code behind them is tested against a local
Postgres or a stand-in on the same machine. The commands follow the documentation of each service. Run a section with your own account before you rely on
that part, and keep the date and the output.

Every command here is a person's. Some cost money, and nothing in CI runs them. Put keys in the environment of your shell or in the secret store of the
platform, never in a file of the repository.

| Section | Needs | Is done when |
|---|---|---|
| [1. A restored Neon branch](#1-a-restored-neon-branch) | a Neon project, and the `neon` command signed in | the check answers `{:ok, %{tables: n}}` for a branch |
| [2. Backups that nobody can delete](#2-backups-that-nobody-can-delete) | an AWS account | a deletion before the date is refused |
| [3. The master key in AWS KMS](#3-the-master-key-in-aws-kms) | an AWS account | `KMS-AWS-SMOKE: PASSED`, and an app starts on it |
| [4. A deploy on Fly.io](#4-a-deploy-on-flyio) | a Fly.io account, a Neon project | the pages of the canary answer |
| [5. The agent with a real model](#5-the-agent-with-a-real-model) | an Anthropic API key | two evals pass, and an approved run ends |
| [6. Payments in Stripe's test mode](#6-payments-in-stripes-test-mode) | a Stripe account, and the `stripe` command signed in | a test card pays for a plan, and money goes back |

## 1. A restored Neon branch

The check compares every table of a restored database with the primary, by the number of rows and a checksum of their content. Choose a quiet moment: what is
written between point 1 and the time in point 2 is reported as a difference.

1. On the primary, in a console of the running app (`bin/<app> remote`), make the manifest. The jobs change all the time, so leave them out:

       manifest = Samen.Backup.Verification.capture(MyApp.Repo, except: ["oban_jobs", "oban_peers"])
       DateTime.utc_now()

2. In another shell, make a branch at that time, and take its address. A branch at a time in the past is what a restore is on Neon:

       neon branches create --project-id "$NEON_PROJECT" --name restore-check --parent 2026-01-31T09:30:00Z
       neon connection-string restore-check --project-id "$NEON_PROJECT"

3. Back in the console, compare. The address holds a password, so take it from a variable or paste it only here:

       url = "postgresql://..."
       Samen.Backup.Verification.verify(
         adapter: Samen.Backup.Restore.RestoredDatabase,
         config: %{url: url, ssl: Samen.Deploy.db_ssl_opts([url]), primary: MyApp.Repo},
         expected_manifest: manifest)

   `{:ok, %{tables: n}}` is the proof. `{:error, {:verification_failed, differences}}` names each table with both counts. `:same_as_primary` means that the
   address is the one of the primary. The connection is read only.
4. Delete the branch: `neon branches delete restore-check --project-id "$NEON_PROJECT"`.

A restore that people will use has more steps, among them the erasures made since: [pitr-gameday.md](pitr-gameday.md), section E. Walk it once with a branch.

## 2. Backups that nobody can delete

This is for dumps you make yourself, with `pg_dump` for example. Samen makes and uploads none. In the mode `COMPLIANCE` nobody can delete a locked object before
its date, the owner of the account included, and you pay for it until then. Try with one day.

    aws s3api create-bucket --bucket "$BUCKET" --object-lock-enabled-for-bucket --region "$REGION" \
      --create-bucket-configuration LocationConstraint="$REGION"        # leave this line out in us-east-1
    aws s3api put-object-lock-configuration --bucket "$BUCKET" \
      --object-lock-configuration '{"ObjectLockEnabled":"Enabled","Rule":{"DefaultRetention":{"Mode":"COMPLIANCE","Days":1}}}'

    pg_dump -Fc "$DATABASE_DIRECT_URL" -f app.dump
    aws s3api put-object --bucket "$BUCKET" --key app.dump --body app.dump        # prints VersionId

Then try to delete that version. It has to fail with `AccessDenied`, with the credentials that may delete anything else:

    aws s3api delete-object --bucket "$BUCKET" --key app.dump --version-id "$VERSION"

A deletion without `--version-id` succeeds and only hides the object; the version is still there. Upload the file again under the same key: the first version stays.
Last, fetch the version, and check that it restores, with `Samen.Backup.Restore.LocalPgDump` as in [backup-cadence.md](backup-cadence.md).

The days of the lock count as a time backups are kept: an erased person's data is in them until then. Declare the longer one of the two in
`config :samen_core, :kms_key_backup_retention_days`.

**Not built.** `Samen.Anchor.S3ObjectLock`, which would keep the heads of the audit log in such a bucket, and `Samen.Files.Storage.S3`, which would keep uploaded files in
S3, refuse every call. An account does not change that; they need an S3 client first.

## 3. The master key in AWS KMS

Only for an app that keeps its people's keys in the database ([ADR-057](../adr/ADR-057-managed-key-store.md)) and wants Amazon to hold the master key instead of two
people.

    aws kms create-key --key-spec SYMMETRIC_DEFAULT --key-usage ENCRYPT_DECRYPT --region "$REGION"      # prints the Arn

Give the app's role `kms:Encrypt` and `kms:Decrypt` on that key and nothing else. With the credentials of that role in the environment:

    cd samen_kms_aws
    export SAMEN_KMS_AWS_KEYS="aws1:arn:aws:kms:REGION:ACCOUNT:key/ID"
    SAMEN_KMS_AWS_LIVE=1 mix samen.smoke.kms_aws

1. The last line is `KMS-AWS-SMOKE: PASSED`.
2. Take `kms:Decrypt` away from the role and run it again: it ends with `FAILED` and says that Amazon refused. Give it back.
3. In an app on a throwaway database, set the wrapper and the variables ([README of the package](../../samen_kms_aws/README.md)), start it, write a contact with an email
   address, and read it on its page.
4. Rotate to a second key, and erase one person: [secrets-rotation.md](secrets-rotation.md), section 5.

## 4. A deploy on Fly.io

An app made with `mix samen.gen.app --deploy` has `fly.toml`, a `Dockerfile` and its own `docs/runbooks/deploy.md`. That page is the procedure, with every secret and
the order. In short, from the directory that holds the app and samen:

    fly auth login
    fly apps create <app>
    fly secrets set ...                                    # the checklist of deploy.md
    fly deploy --ha=false --dockerfile <app>/Dockerfile --config <app>/fly.toml .
    fly scale count 1 --config <app>/fly.toml

One machine serves one database ([ADR-054](../adr/ADR-054-single-instance-per-database.md)). The canary, after the deploy:

    for path in healthz readyz login signup; do curl -sS -o /dev/null -w "$path %{http_code}\n" "https://<app>.fly.dev/$path"; done
    fly logs --config <app>/fly.toml

1. Each answers 200, and `readyz` stays at 200 for ten minutes. `signup` answers something else in an app without mail.
2. Make the first operator, sign in, open `/home` and `/operator`, and write one contact.
3. The log has no line with `[error]`.
4. The image holds no secret: `docker history --no-trunc` of the image, and a search of its files for the value of `SECRET_KEY_BASE`, find nothing.
5. A missing secret stops the start: `fly secrets unset PHX_HOST` on an app nobody uses, look for the message that names it, and set it again.
6. Go back one release as in [rollback.md](rollback.md), and forward again.

## 5. The agent with a real model

Both evals make a few billable calls. They ask that the model reads with a tool and then answers, and that a change it proposes waits for a person.

    cd samen_core
    SAMEN_AI_LIVE=1 ANTHROPIC_API_KEY=... mix test test/ai_eval/agent_live_trajectory_test.exs --only ai_live

`SAMEN_AI_LIVE_MODEL` names another model. Without a key the two tests are skipped, and a skipped test proves nothing: the result line has to say 2 passed.

What the evals do not cover is the run after an approval. In an app with the agent and the package `samen_anthropic` ([ai-quickstart.md](../guides/ai-quickstart.md)):

1. Start a run whose goal needs a change, for example "assign this contact to me", as a person who has a second person in the organization.
2. The run waits, and the proposal is among the approvals. The second person approves it.
3. The change is made once, and the run ends as completed with an answer of the model.
4. Write down the model that answered and the date.

## 6. Payments in Stripe's test mode

Test mode moves no money, and a sandbox of Stripe is the same with data of its own. Use an app made with `mix samen.gen.app --billing stripe`, or yours with the
operator's book in it. Its `README.md` ("Plans and payments") has the variables of each plan.

1. In test mode make one recurring price per plan and activate the customer portal. Put the price ids, and the secret key that starts with `sk_test_`, in the
   environment of the shell. A key that starts with `sk_live_` does not belong here.
2. Forward the events to the app. The command prints the signing secret, which goes into `STRIPE_WEBHOOK_SECRET`:

       stripe listen --forward-to localhost:4000/webhooks/stripe

   An app on a server has an endpoint in Stripe instead, `https://HOST/webhooks/stripe`, with the events `checkout.session.completed`, `checkout.session.expired`,
   `customer.subscription.created`, `customer.subscription.updated`, `customer.subscription.deleted`, `invoice.finalized`, `invoice.paid`,
   `invoice.payment_failed`, `invoice.voided` and `invoice.marked_uncollectible`.
3. `mix <app>.plans.sync`, then start the app. As the owner of an organization start a plan on `/plan`, and pay with the card 4242 4242 4242 4242. `/plan` shows the
   plan, a feature of it answers `true` in `<App>.Plans.entitled?/2`, and "Manage payment" opens the portal.
4. As an admin of the operator open the actions of that account (`/operator/accounts/<id>/actions`). Change its plan: Stripe has the other price on the subscription. Give a
   part of the paid invoice back: Stripe has one refund, and the page says so.
5. In another organization start a plan with the card 4000 0000 0000 0341, which is accepted and then fails to pay, on a price with a trial of one day or with a test clock that you
   move past the next payment. `Samen.Scopes.Billing.DunningCase` has the invoice, and the features stay for the days of `:billing_grace_days`. Mark the invoice as uncollectible in
   Stripe: the case closes and the features do not come back. Do it once more and void the invoice, or pay it with a good card: then nothing of it is owed.
6. Cancel the first plan in the portal. `/plan` shows until when it runs.
7. `stripe events resend <id>` of an event that arrived already changes nothing.
8. Only for metered usage, which is experimental: follow "Metered usage" in [generators.md](../guides/generators.md) with a meter whose aggregation is **Last**, record some usage, let
   `Samen.Billing.UsageReportWorker` run twice, and compare the meter in Stripe and the next invoice with your own total. The events
   `v1.billing.meter.error_report_triggered` and `v1.billing.meter.no_meter_found` say what Stripe could not use.

Write down the version of Stripe's API that the account has, the date, and each answer that differs from what the pages say. A live key comes after that, with a small amount
of your own.
