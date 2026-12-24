# Secrets rotation

Rotation procedures for the fail-closed secret set a deployed Samen app reads at boot
(`config/runtime.exs`, ADR-024/AC-G16-2): `DATABASE_URL`, `SECRET_KEY_BASE`, `PHX_HOST` — and the key directory `SAMEN_KMS_KEY_DIR` (a path, not a secret value; section 3) — plus the per-webhook HMAC signing secret, which is
vaulted data, not an env var. Also see the generated per-app [`deploy.md`](deploy.md) for the
original secrets checklist.

**Fail-closed contract:** `config/runtime.exs` **raises** a named error on any missing or
empty secret at boot. Never unset a secret before its replacement is set and confirmed — a
gap boots nothing.

| Secret | Where set | Rotation trigger | Downtime/impact | Steps |
|---|---|---|---|---|
| `DATABASE_URL` | `fly secrets` (Neon connection string) | Credential compromise, scheduled rotation, Neon role change | Zero, if rolled per §1 | §1 |
| `SECRET_KEY_BASE` | `fly secrets` | Compromise, scheduled rotation | Invalidates existing sessions/signed cookies — forced re-login | §2 |
| `SAMEN_KMS_KEY_DIR` (the key directory) | the platform's environment, next to the volume | Moving the directory to another volume | None if the directory is copied whole and verified first; a new directory without the old keys makes every vaulted field unreadable | §3 |
| `SAMEN_KMS_MASTER_KEYS` (the master key of the managed key store) | the platform's secret store, and one full copy with each of two keepers | A leak, a keeper who leaves, scheduled rotation | None: two deploys, the app serves throughout. Destroying the old key makes every backup that needs it unreadable, so that step waits | §5 |
| Webhook HMAC signing secret (`pii_wh_signing_secret`) | Vaulted per-webhook field, minted via governed Primitives webhook resource | Compromise, scheduled rotation, consumer offboarding | Per-webhook; old signature verification breaks for that endpoint once retired | §4 |

---

## 1. `DATABASE_URL` (Neon DB credentials)

Zero-downtime path: Neon supports multiple roles/passwords per branch, so a new credential
can be minted and validated before the old one is retired.

1. In Neon, create a new role password (or a new role) for the target branch — do NOT delete the old one yet.
2. Build the new `DATABASE_URL` (`postgres://…/<db>?sslmode=require`).
3. Set the new secret without unsetting the old: `fly secrets set DATABASE_URL=<new-url>`.
4. Fly performs a rolling restart on `secrets set` — machines pick up the new value on restart; watch `/readyz` (`:repo` check) across the rollout to confirm connectivity before proceeding.
5. Let in-flight connections on old machines drain naturally (Fly's rolling restart handles this — no manual connection draining needed for a `fly secrets set` deploy).
6. Once all machines are healthy on the new credential, revoke/delete the old Neon role password.
7. Confirm `/readyz` stays green post-revocation (proves nothing was still using the old credential).

## 2. `SECRET_KEY_BASE` (session/cookie signing)

Rotating this key **invalidates every existing session and signed cookie** — Phoenix verifies
signatures against the currently configured key, so old signatures fail verification
immediately on rotation. There is no key-versioning scheme in the base app by default; treat
rotation as a forced global re-login unless the deployed app has been extended with a
multi-key verifier (check the app's endpoint config for a `signing_salt`/key list before
assuming otherwise).

1. Generate a new value: `mix phx.gen.secret` (≥64-byte random string).
2. If the app supports staged rotation (multiple accepted signing keys), configure the new key as an additional accepted key first, deploy, then flip it to primary in a second deploy, then remove the old key in a third — this avoids a hard cutover. If it does not, skip to step 3 and accept the forced re-login.
3. Set the new secret: `fly secrets set SECRET_KEY_BASE=<new-value>`.
4. Communicate the impact ahead of the window if this is a synchronous cutover — every logged-in user is signed out and any outstanding signed URL/token (e.g. email confirmation links) becomes invalid.
5. Confirm `/readyz` and a fresh login flow work post-rotation.

## 3. The key directory (`SAMEN_KMS_KEY_DIR`)

Only for an app on the file store. An app on the managed key store has no key directory: section 5.

The file-backed key store (`Samen.Kms.FileBacked`) keeps the vault's master key (`master.key`) and the per-subject wrapped
keys (`subjects/`) in the directory `SAMEN_KMS_KEY_DIR` names. The file-backed store has no command that replaces
`master.key` in place, and no key is ever created over an existing directory that holds keys. What you can do is move the
directory:

1. Take a backup of the directory (`master.key` together with `subjects/`) and of the database first. Keep these backups for the normal backup retention.
2. Stop every instance (one deployment has one key directory; a second machine uses the same volume).
3. Copy the whole directory to the new volume, keeping the owner (the user the app runs as), mode `0700` for the directory and
   `subjects/`, and mode `0600` for `master.key`. The new location must be on storage that outlives a redeploy and outside the release.
4. Point `SAMEN_KMS_KEY_DIR` at the new directory and run `bin/<app> eval 'Samen.Kms.assert_prod_adapter_ready!()'` with the
   production variables (no instance is serving, so the check may finish interrupted erasures and remove stale temporary files):
   no output means the directory is usable; otherwise it exits non-zero naming the cause.
5. Start the app; confirm `/readyz` (the `:kms` check) and a read of a vaulted field.
6. Once vaulted reads work from the new directory, delete the old directory. It is a live copy of every key and would keep the
   key of any subject erased from now on; an erasure is complete only when no copy of its key remains outside the backups, and
   those expire with the retention of step 1.

## 4. Webhook HMAC signing secret

Each webhook's signing secret is a **vaulted per-webhook field**
(`pii_<abbrev>_signing_secret`, e.g. `pii_wh_signing_secret`), minted through the governed
Primitives webhook resource. It is **not an environment variable** and is not touched by `fly
secrets` at all — rotation is scoped to a single webhook, not the whole app.

1. Mint a new signing secret on the target webhook via its governed action (the Primitives
   webhook resource's mint/rotate action — do not write the field directly; it goes through
   the same PII write-guard chokepoint as any other vaulted field).
2. Surface the new secret to the webhook's consumer (whoever verifies the HMAC on the
   receiving end) through your normal out-of-band credential handoff — the secret itself is
   never logged or displayed outside a governed reveal.
3. Roll the consumer to verify against the new secret. If the consumer needs a grace window,
   check whether the webhook resource supports holding both an active and a prior secret
   during rotation; if not, this is a hard cutover — coordinate timing with the consumer.
4. Once the consumer confirms verification against the new secret, retire the old secret on
   the webhook resource.
5. Confirm a live webhook delivery round-trips (signed, delivered, verified) post-rotation.

## 5. The master key of the managed key store (`SAMEN_KMS_MASTER_KEYS`)

Only for an app on `Samen.Kms.DatabaseBacked` (ADR-057). Its master key opens every person's key. Whoever loses it loses every
protected field, in the live database and in every backup. Three places hold it: the platform's secret store, and **two people who
each keep a full copy, in two places that are not the database provider** (a password manager of their own, a sealed envelope in a
safe). The commands call them keeper 1 and keeper 2. Write down who they are outside the database.

`mix samen.kms.rotation status` prints at any time what is done and what comes next. On a packaged release every
`mix samen.kms.rotation <words>` below is `bin/<app> eval '<App>.Release.kms_rotation(["<word>", ...])'`; the commands print the exact
line. The names `k1` (old) and `k2` (new) are examples.

**Change it**

1. Make the new key on a computer you trust: `mix samen.kms.generate_master_key --name k2`. It prints `k2:<key>` once.
2. Give it to both keepers now, each over a way that is not the other's. Each stores the whole entry, name included.
3. First deploy: add it **behind** the current one, `SAMEN_KMS_MASTER_KEYS="k1:<key>,k2:<key>"`. Wait until every instance runs it.
4. Second deploy: put it **in front**, `SAMEN_KMS_MASTER_KEYS="k2:<key>,k1:<key>"`. New keys are now wrapped under `k2`.
5. `mix samen.kms.rotation rotate --to k2`. The app goes on serving. A run that stops is run again and goes on where it was. Exit
   code 0 means that no key is under another master key.
6. `mix samen.kms.rotation verify` opens every key.
7. **Each keeper confirms**, with the copy they stored and not with the one from step 1:
   `mix samen.kms.rotation confirm k2 --keeper 1 --stored`, then the same with `--keeper 2`. The command reads the copy from standard
   input and checks that it opens this database's keys. Do not put the copy on the command line; it would stay in the shell's history.
   A copy that is refused is the wrong one: get the right one now, while it still exists.

The rotation is done. `k1` stays in the variable, and with both keepers, because backups made until now need it.

**Retire the old one**, one backup-retention period later (`config :samen_core, :kms_key_backup_retention_days`)

8. `mix samen.kms.rotation retire k1` changes nothing and prints what still stands in the way, with the date.
9. Take `k1` out of the variable **and** out of the platform's secret store, its history included, and deploy.
10. **Each keeper destroys the copy of `k1`** and says so: `mix samen.kms.rotation confirm k1 --keeper 1 --destroyed`, and the same with
    `--keeper 2`. The command refuses while anything else is missing, because a destroyed copy does not come back.
11. `mix samen.kms.rotation retire k1 --every-copy-destroyed`. This puts on record what you say. The framework cannot check that a
    copy is destroyed or that there is no other one.

From then on a backup that needed `k1` is unreadable for everybody, and an app that still holds `k1` does not start.

**When the master key leaked.** Do steps 1 to 7 at once. A leaked key opens the wrapped keys in every backup, so decide whether you can
do without the backups made until now. If so, take a fresh backup first, then do steps 9 to 11 with
`--before-backups-expire --reason "<why>"` on `confirm --destroyed` and on `retire`. It waives the wait and nothing else, and the audit
log keeps the reason: name a ticket, not a person. Whoever has both the leaked key and a copy of the database can read it, whatever
you retire.

**When a keeper leaves or loses the copy**, the same steps apply: a copy that is not known to be destroyed is a leaked one.

**A cloud key service** (a wrapper of its own, `config :samen_core, :kms_wrapper`) has no copy for people to keep; for its versions steps
2, 7 and 10 fall away.

**From the keepers to Amazon's key service.** `samen_kms_aws/README.md` says how to create the KMS key and what to set. Not yet run
against AWS: run its smoke test with your account, and rehearse the move on a copy of the database.

1. First deploy: add the package, `SAMEN_KMS_AWS_KEYS="aws1:<ARN>"` and the credentials, with Amazon **behind** the keepers:
   `config :samen_core, :kms_wrapper, [Samen.Kms.Wrapper.Local, SamenKmsAws.Wrapper]`. The start check does not ask Amazon yet: nothing is
   wrapped under its key.
2. Second deploy: Amazon **in front**, `[SamenKmsAws.Wrapper, Samen.Kms.Wrapper.Local]`.
3. `mix samen.kms.rotation rotate --to aws1`, then `verify`.
4. Keep `k1`, in the variable and with both keepers, until the backups made before step 3 have expired. Then retire it with steps 8 to 11
   above. When it is out of the variable, take `Samen.Kms.Wrapper.Local` out of the list too: a production build refuses an empty
   `SAMEN_KMS_MASTER_KEYS` while the list names it.

**From Amazon back to the keepers.** Make a **new** master key, `k2`, and give it to both keepers. Then the same two deploys with the order
of the list the other way round, `rotate --to k2`, and both keepers confirm `k2`. One backup-retention period later take `aws1` out of
`SAMEN_KMS_AWS_KEYS` and `SamenKmsAws.Wrapper` out of the list, deploy, and schedule the deletion of the KMS key at Amazon. When Amazon has deleted it (7 to 30 days),
`retire aws1 --every-copy-destroyed`. Going back to `k1` works too, but then `aws1` cannot be retired: an older version is still in use.
