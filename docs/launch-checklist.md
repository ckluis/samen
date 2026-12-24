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

## 1 · Auth — turn on the launch gate **[BLOCKER]**

The dev/dogfood path trusts a `?org=<uuid>` query param as identity. A real launch MUST derive
the tenant actor from an authenticated session. The seam is built (ADR-031); you arm it and bring
the credentials.

- [ ] **Arm the gate.** Set `config :driftwood, :auth_required?, true` in your prod config. This
      flips `Samen.Web.CurrentOrg`'s actor derivation to fail-closed: no authenticated principal →
      no actor; an org outside the user's authorized set → never resolved.
- [ ] **Bring an identity provider.** Either:
  - run **`mix phx.gen.auth`** in the host and have its `log_in_user` call
    `Samen.Web.Auth.put_current_user(conn, user_id)` on success; or
  - wire an **external IdP** (OIDC/SAML) callback that does the same; or
  - for a bounded internal launch, provision **`config :driftwood, :auth_credentials`** records
    (the reference PBKDF2 verifier — see ADR-031 §4). NEVER commit a credential to the repo.
- [ ] **Point the membership seam at real rows.** For production, change the router's
      `:authorized_orgs` label from `{Driftwood.Auth, :authorized_org_ids, []}` to a function over
      `Identity.Membership` (the authorization source of truth), so a user's org set is their real
      memberships, not the credential store.
- [ ] **Verify.** An unauthenticated request to a tenant route redirects to `/login`; a logged-in
      user only ever reaches their own orgs; `?org=<someone-else>` lands them on their own org.
- [ ] *(carry)* Operator-plane (SaaS-staff) auth: the `/operator/*` surfaces still assume a
      trusted seat. Gate them with the same principal seam before exposing them off-localhost.

## 2 · Email delivery — bring an ESP **[HONESTY]**

Outbound email today routes through the fail-honest delivery boundary (`Samen.Delivery.Adapter`):
`LocalSink` captures in dev; the `Smtp`/`Api` skeletons return `{:error, :not_configured}` rather
than faking a send. A marketing "send" will not actually deliver until you wire a provider.

- [ ] **Follow `docs/guides/byo-esp.md`** — implement the `Samen.Delivery.Adapter` behaviour in
      your HOST (gen_smtp, or an HTTP ESP: SendGrid/Postmark/SES), supply creds via config, and
      confirm `configured?/1` returns `true` only when creds are present.
- [ ] **Verify** a real send reaches `:delivered` only via a configured adapter returning
      `{:ok, receipt}` (Invariant D1) — an unconfigured adapter blocks, never lies.

## 3 · Billing — bring live Stripe keys **[HONESTY]**

The Stripe mirror schema is real; `SyncAdapter.Stub` returns `{:ok, %{stub: true}}` (labeled).

- [ ] Implement the `SyncAdapter` behaviour against the live Stripe API; supply live keys via
      secrets (never committed). Until then, billing is a governed mirror with a stubbed sync —
      honest, but not moving real money.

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

## 6 · Production drills **[DRILL]**

- [ ] **Neon PITR** restore drill (the crypto-shred game-day rehearses the erasure math locally), with `kms.after_restore`
      before the restored database serves people ([runbook](runbooks/pitr-gameday.md) §E step 4).
- [ ] **KMS key rotation / destruction** rehearsal against the real store (the managed store: [secrets rotation](runbooks/secrets-rotation.md) §5).
- [ ] **ClickHouse ClickPipes** activation if you use the CDC analytics tier.

---

## The honest boundary, restated

Every item above is a place where samen **refuses rather than pretends**: an unconfigured ESP
blocks the send, a stubbed Stripe sync is labeled, a missing KMS secret raises at boot, and — as
of F2 — an unauthenticated prod request gets no actor. The launch gate is walking this list until
each fail-honest boundary is backed by the real provider you bring.
