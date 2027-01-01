# First Real Launch — the operator gate

**What this is.** Samen ships the close-the-first-contract 80% and a fail-honest boundary around
everything it does NOT own. The gap between "the dogfood boots on localhost" and "a paying tenant
logs in tomorrow" is a short, bounded list of **operator** tasks — the things that are honestly
labeled as YOUR job because a framework cannot safely own your identity provider, your payment
keys, your email reputation, or your KMS. This is that list. Walk it top-to-bottom to take a
vertical live. Each item is a config/secret/provider you bring, wired into a seam that already
exists. The app's keys are yours to keep (section 4): in a protected folder, or in the database under
a master key that two people keep or that Amazon's key service holds.

Legend: **[BLOCKER]** = a real tenant cannot safely use the product until this is done ·
**[HONESTY]** = the boundary is fail-honest today (it refuses rather than lies), so shipping
without it degrades gracefully but is not a breach · **[DRILL]** = a production-readiness rehearsal.

---

## 0 · Before you start

- [ ] Pick the vertical (`driftwood` is the worked reference for every item below).
- [ ] Read `docs/adr/ADR-031-byo-auth-launch-onramp.md` (auth), `docs/guides/byo-esp.md` (email),
      and `docs/adr/ADR-024-generated-deploy-fail-honest.md` + the generated `runbook.md` (deploy).
- [ ] Confirm the tree is green: `./ci.sh` ends `ROOT CI: ALL PASSED`.

## 1 · Sign-in **[BLOCKER]**

An app from `mix samen.gen.app` has sign-in, sign-up, invitations, two-factor codes and OIDC, and asks for them in production by itself: it does not start with
`auth_required?: false`.

- [ ] **Make the first operator** on the packaged release: `bin/<app> eval '<App>.Release.operator_create(["you@example.com"])'` (the generated `docs/runbooks/deploy.md`
      has the order). Only an owner or admin of the organization that `:operator_org_id` names opens `/operator/*`.
- [ ] **OIDC, if you want it:** configure your provider (`Samen.Web.Auth.Oidc`). SAML is not built ([sso-saml-seam.md](guides/sso-saml-seam.md)).
- [ ] **An app that keeps its own sign-in**, such as `driftwood` here, sets `config :<app>, :auth_required?, true`, calls `Samen.Web.Auth.put_current_user(conn, user_id)`
      after a good password, and points `:authorized_orgs` and `:operator_authority` at real memberships ([ADR-031](adr/ADR-031-byo-auth-launch-onramp.md)). Its
      `:auth_credentials` and `:operator_roster` are empty in this repository; never commit one.
- [ ] **Verify.** Without signing in, a page leads to `/login`. A person only reaches their own organizations, and `?org=<another>` does not change that. A tenant's owner does not
      reach `/operator`.

## 2 · Email **[HONESTY]**

- [ ] **Choose:** a generated app has Postmark wired and starts in production with `POSTMARK_SERVER_TOKEN` and `MAIL_FROM`, or with `MAIL_PROVIDER=none` and no mail at all. For
      Amazon SES or Resend take their package; for another service write a `Samen.Delivery.Provider` ([byo-esp.md](guides/byo-esp.md)). `Samen.Delivery.Smtp` and `Samen.Delivery.Api` send nothing.
- [ ] **Verify** with one real message: `mix samen.smoke.postmark` (or `.ses`, `.resend`), then an invitation from the app. A provider without its settings refuses the send.

## 3 · Billing **[HONESTY]**

- [ ] `mix samen.gen.app --billing stripe` writes an app that sells its own plans through `samen_stripe`. Set `STRIPE_SECRET_KEY` and `STRIPE_WEBHOOK_SECRET`; until both are there, the page lists the
      plans and says that payments are not set up.
- [ ] **Verify** with test keys first: buy a plan, see it on `/operator/billing`, and cancel it in Stripe. This was never run against Stripe here.

## 4 · Secrets & KMS — real key material **[BLOCKER]**

- [ ] **Key store: choose one of two.** The file store (`Samen.Kms.FileBacked`, what a generated app has) keeps each person's key in a
      protected folder outside the database and needs a durable volume. The managed store (`Samen.Kms.DatabaseBacked`,
      `mix samen.gen.app --key-store database`, [ADR-057](adr/ADR-057-managed-key-store.md)) needs no volume: each person's key is
      stored in the database, encrypted under a master key that is kept outside the database and its backups. Its price: database
      backups made before an erasure still contain that person's key in encrypted form until they expire, and after restoring a
      backup the erasures made since must be applied again (`kms.after_restore`).
- [ ] **On the managed store:** make the master key once (`mix samen.kms.generate_master_key`), set `SAMEN_KMS_MASTER_KEYS` in the
      platform's secret store, and give a full copy to **two people**, who keep it in two places that are not the database provider;
      each confirms the copy ([secrets rotation](runbooks/secrets-rotation.md) §5). A production build refuses to start without the
      variable. Declare how long database backups are kept (`config :samen_core, :kms_key_backup_retention_days`).
- [ ] **On the file store:** dev uses `priv/dev_keystore/` (gitignored). A production build keeps
      its master key in a directory you configure, and refuses to start without it: set `SAMEN_KMS_KEY_DIR`
      to an absolute path on durable storage that is case-sensitive and supports hard links (a mounted volume in a container), owned by the user the app
      runs as, mode 0700, and create the key once with
      `MIX_ENV=prod mix samen.kms.create_master_key --dir /path` (a release:
      `bin/<app> eval 'Samen.Kms.KeyDir.create_master_key!("/path")'`). **Back up `master.key` together with
      `subjects/` and the database**; erasure of a subject is immediate for live decryption and complete when the
      backups that hold its key have expired: declare how long they are kept with
      `config :samen_core, :kms_key_backup_retention_days` (step B18 of the upgrade guide); until then the post-shred
      oracle checks `backup_pitr` and `kms_attestation` report "not complete until <timestamp>" or "retention not
      declared". `/readyz` answers 503 when the running node's key directory is gone, replaced or incomplete;
      `mix samen.doctor` checks that the configured directory has `master.key` and `subjects/`. An existing deployment moves its directory as described in
      [docs/upgrade/from-v0.1.0.md](upgrade/from-v0.1.0.md), step A9. The file store on a durable volume is
      a supported single-instance store, and the one a deployment generated with `--deploy` selects.
      **Without a volume:** the managed key store (`Samen.Kms.DatabaseBacked`, ADR-057) keeps the keys in the database, wrapped
      under a master key two people keep (`mix samen.gen.app --key-store database`). With an AWS account, AWS KMS can hold
      that master key ([samen_kms_aws](../samen_kms_aws/README.md)). That package was **not yet run against AWS**: run
      `SAMEN_KMS_AWS_LIVE=1 mix samen.smoke.kms_aws` with your account first. `Samen.Kms.assert_prod_adapter_ready!/1`, called at a
      host's `Application.start/2`, refuses to boot a production host whose adapter says it is a skeleton
      (`__kms_skeleton__?/0`) or is not ready, with an error naming what is missing.
- [ ] **`SECRET_KEY_BASE` / `DATABASE_URL` / `PHX_HOST`.** Injected from the environment by the
      deploy runtime (it raises naming any missing secret). Never commit them.
- [ ] Confirm `/readyz` returns 200 only when Postgres + the KMS wrapped-DEK store + Oban all
      answer (it is the deploy traffic gate; `/healthz` stays a static liveness 200).

## 5 · Deploy **[BLOCKER]**

- [ ] Generate/adopt the deploy artifacts (`mix samen.gen.app --deploy` or the committed
      `fly.toml`/`runtime.exs` pattern); front the endpoint with TLS; point `DATABASE_URL` at a
      managed Postgres (Neon) branch. See `docs/adr/ADR-024-*` and the generated `runbook.md`.
- [ ] Run **one** instance per database ([ADR-054](adr/ADR-054-single-instance-per-database.md)):
      `fly deploy --ha=false`, `fly scale count 1`. Fly's default is two machines, and a second
      instance weakens the replay-nonce cache, the AI kill switch and the rate limiter. If `DATABASE_URL`
      goes through a transaction pooler (PgBouncer, Neon's `-pooler` host), also set `DATABASE_DIRECT_URL` to the DIRECT
      connection string (`Samen.SingleNode`'s `lease_url`): a pooled lease is a misconfiguration: it latches `single_node: UNKNOWN (connection_pooler)` once its statements land on different server connections, and until then (or, for the OTHER instances, once the pooler recycles the server connection that holds its locks) an instance can read `single` while a second one serves. An empty `DATABASE_DIRECT_URL` counts as unset.

- [ ] **Uploaded files, if the app has the Files page:** make a directory on storage that outlives a deploy, owned by the user the app runs as, and set `SAMEN_FILES_DIR` to it.
      Without it the page says that the app cannot take files. Back the files up together with the database.
- [ ] **Choose a virus scanner for them.** A file is locked, and nobody can open it, until a scanner calls it clean. Samen brings none. Choose: none (files stay locked);
      a ClamAV that you install as a program of its own, under its own licence, with `SAMEN_FILE_SCANNER=clamav` and `SAMEN_CLAMAV_ADDRESS`; or a module of yours
      (`Samen.Files.Scanner`). Then run `bin/<app> rpc 'IO.inspect(Samen.Files.check_scanner())'`: it answers `:ok` when the scanner clears a harmless line and reports the test file.

## 6 · Production drills **[DRILL]**

- [ ] **Neon PITR** restore drill (the crypto-shred game-day rehearses the erasure math locally), with `kms.after_restore`
      before the restored database serves people ([runbook](runbooks/pitr-gameday.md) §E step 4).
- [ ] **KMS key rotation / destruction** rehearsal against the real store (the managed store: [secrets rotation](runbooks/secrets-rotation.md) §5).
- [ ] **ClickHouse ClickPipes** activation if you use the CDC analytics tier.

---

## The honest boundary, restated

Every item above is a place where samen **refuses rather than pretends**: an unconfigured email service blocks the send, a page without payment keys says so,
a missing key-store secret stops the start, and a request without a sign-in gets no actor in production. The launch gate is walking this list until
each boundary is backed by the real provider you bring. The commands for the parts that were never run here are in [real-accounts.md](runbooks/real-accounts.md).
