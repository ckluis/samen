# ADR-057 — A managed key store: wrapped keys in the database, master keys outside it

- **Status:** **ACCEPTED (2026-12-23); IN BUILD.** Built: the wrapper and its contract, wrap format 2 and the keyring
  (section 3), the tables, the store and its verifier (section 4), the start check and the oracle's question to a copy (section 5),
  restore detection (section 6), rotation (section 7), import and the way back (section 8), generated apps, their release and its drill
  (section 9), and Amazon's key service as a wrapper (section 3), which was not yet run against AWS. A production build starts on
  the store.
- **Date:** 2026-12-23
- **Amends:** ADR-001 (a second place for the wrapped keys, with a promise of its own), ADR-046 §1 (what key destruction reaches),
  ADR-054 (the row and the consequence about the key store), ADR-055 §1 (a second schema component).
- **Governs:** `Samen.Kms.Wrapper`, `Samen.Kms.Wrapper.Local`, `Samen.Kms.Wrapper.Together`, the package `samen_kms_aws`, `Samen.Kms.WrapperCase`, `Samen.Kms.Keyring`,
  `Samen.Kms.Crypto.wrap_bound/4` and `unwrap_bound/4`, `mix samen.kms.generate_master_key`,
  `Samen.Kms.DatabaseBacked`, `Samen.Kms.SubjectKeyRow`, `Samen.Kms.StoreSchema`, `Samen.Kms.StoreCheck`,
  `mix samen.verify.kms_store`, `Samen.Kms.StoreHealth`, `Samen.Kms.StoreWords`, `Samen.Kms.start_check!/1`,
  `Samen.Kms.Fingerprint`, `Samen.Kms.ErasureList.ExportWorker`, `Samen.Kms.Rotation`, `mix samen.kms.rotation`,
  `Samen.Kms.Import`, `Samen.Kms.Export`, `Samen.Kms.Move`, `Samen.Kms.KeyFolder`, `mix samen.kms.import`, `mix samen.kms.export`,
  `mix samen.gen.app --key-store`, `samen_core/priv/gen_app_key_store_probe.exs`.

---

## 1. Decision

Samen has two key stores for production, one contract (`Samen.Kms`):

| | File store, `Samen.Kms.FileBacked` | Managed store, `Samen.Kms.DatabaseBacked` |
|---|---|---|
| A person's key | random, one per person | the same |
| Where it is, wrapped | a protected folder outside the database | a table of the app's database |
| Master key | `master.key` in that folder | the app's environment, or Amazon's key service |
| What must be backed up | the database and the folder | the database, and once the master key |
| Database backup taken before an erasure | does not contain the person's key | contains it, wrapped |

The file store stays, supported as it is. An app changes stores only by an explicit import. The managed store is for an app that
cannot, or would rather not, keep a volume. A generated app is on the file store unless `mix samen.gen.app --key-store database` says
otherwise.

## 2. What erasing a person means in the managed store

Erasing a person clears their wrapped key in one committed statement. From that commit the running app cannot read their protected
fields. Earlier copies of the row remain for a while in dead rows, the write-ahead log, replicas and every database backup taken
before the erasure. Each is still wrapped: useless without the master key, readable with it.

So the erasure is complete with respect to backups when those backups have expired, and **after a backup is restored the
erasures made since that backup must be applied again** (`mix <app>.kms.after_restore`). The file store does not need that for
protected fields, because its keys are not in the database. This is the price of the managed store, and every text about it says so.

The sentences that may be used for it:

- "Erasing a person destroys their key. The running app can no longer read their protected fields. Database backups made earlier
  still contain that key in encrypted form until they expire."
- "Each person's key is stored in the database, encrypted under a master key that is kept outside the database and its backups."

The sentences that may not: that a restore cannot bring a key back, that the key is outside the backups, that a person is erased
from backups. They hold for the file store only.

**The bound that rotation gives.** A rotation re-wraps the live keys under a new master key and changes nothing in older backups.
Those may hold the same key under each version it ever had, so a key is beyond recovery only when every version from its first to
its last is destroyed. The tombstone records both. A version is retired one backup-retention period after the rotation that
replaced it; "retired" is the operator's statement that every copy of that master key is destroyed.

## 3. The wrapper and its keys

**A wrapper holds the master keys** (`Samen.Kms.Wrapper`: `wrap/2`, `unwrap/3`, `versions/0`, `readiness/1`). The store never sees
one. `Samen.Kms.Wrapper.Local` takes them from the environment; a cloud key service is another wrapper, named by
`config :samen_core, :kms_wrapper`. Two people who keep the master key are the normal path, and a key service is an option. `Samen.Kms.WrapperCase` is the contract as tests, for the wrappers in this repository and for a
package of its own.

**Wrap format 2.** `Samen.Kms.Crypto.wrap_bound/4` is AES-256-GCM as before, with a leading format byte, and it authenticates the
subject and the master key version. A wrapped key copied to another person's row, or said to be of another version, does not open.
The file store keeps format 1: its files stay as they are.

**The keyring.** `SAMEN_KMS_MASTER_KEYS="k2:<key>,k1:<key>"`: a name (`k` and 1 to 6 digits), a colon, 32 bytes in URL-safe base64;
the first is current. `Samen.Kms.Keyring` refuses a variable that is missing, malformed, of a wrong length or with a name or key
twice; the refusal names the variable, the entry's position and the command, and quotes nothing of it. A production build also
refuses the published development key, which is what an unset variable reads as elsewhere.

The keyring is held outside every process, behind functions, and the variable is removed from the environment of the running system
once it is read. The platform's secret store, the environment the operating system started the process with, and a memory dump can
still show a key. An operator who cannot accept that uses a cloud wrapper.

`mix samen.kms.generate_master_key` prints a new entry once. A lost master key is the loss of every protected field. The normal way
to keep it is two people who each keep a full copy, in two places that are not the database provider.

**Amazon's key service** is the package `samen_kms_aws`. It asks AWS KMS to `Encrypt` and `Decrypt` each subject's key under a KMS key
named by its ARN; an alias is refused, because it can be pointed at another key. Not `GenerateDataKey`: a rotation wraps a key that
exists. The encryption context binds the wrapped key to the version and to a hash of the subject's id. The id itself is not sent,
because Amazon's log keeps the context longer than an erasure lasts. Nothing is cached, so every read of a protected value is a
request, and an outage of Amazon makes protected values unreadable. Tested against a stand-in; **not yet run against AWS**.

**Several wrappers at once** (`Samen.Kms.Wrapper.Together`): `:kms_wrapper` takes a list, and its first member wraps new keys. The names of
the versions say whose they are (`k1`, `aws1`); a name held twice is refused. Moving from the keepers to Amazon is therefore the
rotation of section 7, with the same two deploys, and so is the way back.

## 4. The tables, the store and its verifier

**The tables** are a schema component of their own, `samen_kms_store` (ADR-055), because only an app that chooses this store has
them. The host's delegate migration calls `Samen.Kms.StoreSchema.up/2`. `kms_subject_key` has one row per person: `active` with the
wrapped key, `shredded` without it and with the attestation, or `exported` without it when the key went back to the file store.
`kms_key_version` holds a check value per master key version. `kms_store_state` is one row for what the later parts record.

The database itself keeps an erasure on record: a check allows no wrapped key beside a tombstone, a trigger refuses to change the
row of an erased person, and no row is deleted or truncated. A rollback of the component is refused while `kms_subject_key` has a
row, and `SAMEN_SCHEMA_ALLOW_DATA_LOSS` does not change that: the rows are the only copy of the keys.

**The store** (`Samen.Kms.DatabaseBacked`) works in the repo named by `:vault_repo`, inside the caller's transaction:

- Creating a key inserts and then answers with the stored row, so concurrent first writers get one key. A creation that rolls back
  leaves none, and an erasure is final when its transaction commits.
- The first key starts the store with a key of its own, under the reserved subject `sys:store`. The store's identity (what a
  database is bound to, `Samen.Kms.Binding`) is an HMAC under that key, so it survives a rotation. An empty store beside live vault
  rows, or in a database bound to another store, makes no key.
- A key is made only under a master key whose check value opens: another key under a known name makes none.
- A row says whether a person has a key, without a master key. Opening one needs the master key; a master key that is missing, or a
  database that does not answer, is `:unavailable`, never "destroyed" and never "absent".
- `backups_disabled?/0` is `false`. An erasure counts as complete with respect to backups when the declared retention has passed.
- The statements that carry a wrapped key are kept out of the log and out of telemetry.

**The verifier** (`mix samen.verify.kms_store`): the tables equal the committed snapshot, checks and triggers included; no rewrite
rule is on them; no publication, no catalog row and no Ash resource names them.

## 5. Starting an app, and a copy of its database

**The start check** (`c:Samen.Kms.start_check/1`, asked by `Samen.Kms.start_check!/1`). What is wrong with this store is in the
database, so it is asked when the database is up: by the server (`Samen.Schema.Status`, a child right after the repo, so before a job runs or a request is answered) and by every server command except
the key store commands (`Samen.Identity.AccountBoot.start!/3`), which are the way out. It refuses in every environment, makes no key
and changes none:

| Found | Refused with |
|---|---|
| the keyring cannot be read | the wrapper's own text; a production build says it before the database starts |
| the tables are not there | the migration to run |
| keys are wrapped under a master key the app does not have | its name and the number of people |
| a master key is not the one recorded under its name | its name |
| a retired master key is still in the keyring | its name and the day it was retired |
| the store's own key does not open | the backup to restore |
| the store is empty, and the database is bound to another store or holds live protected data | the store to configure, or the backup to restore |
| the database does not answer | that |

`store_status/0` gives the same findings as causes, for `/readyz`, `mix samen.doctor --db` and the key store commands. The optional
callback changes nothing for a store that does not have it: the file store is checked where it was.

**A copy of the database.** The destruction oracle asks the live store whether a person's ciphertext can be opened. For this store that
says nothing about a restored copy, which carries its own key rows, so it also asks the copy (`c:Samen.Kms.key_in_copy/2`): a copy
that still holds the person's wrapped key is a violation, whether or not a master key for it is at hand.

**Words.** The messages that serve every key store take their nouns and advice from `Samen.Kms.StoreWords`.

## 6. A restored database

A restored database holds the keys of the people erased since its backup, and nothing in it says so (section 2). The store therefore
records which database it is in (`Samen.Kms.Fingerprint`, the row of `kms_store_state`):

| Value | Read from | Another one after |
|---|---|---|
| the cluster's identifier | `pg_control_system()` | a restore into a new cluster |
| its timeline | the name of the write-ahead log file in use | a restore to a point in time, a replica that takes over |
| the database's id | `pg_database` | a dump loaded into a new database |

The timeline comes from the log file in use, because the control file shows the new one only after the next checkpoint. The first
start on a database records the values. The app compares them when it starts and once a minute.

- **A value differs.** A production start is refused (`:restored`), after every check of section 5; elsewhere the log says it. A running app
  says it in the log and as a line of `/readyz`, and goes on. Key store commands run.
- **A value cannot be read**, by the role of the app or on the server it runs on. The others are compared, and the log, `/readyz`
  and the doctor say "restore detection is not available". They never say that all is well. A value that becomes readable is
  recorded at the next start.
- **`kms.after_restore`** applies the erasures the restored database lacks and records this database as the one in use when it left nothing
  undone: no erasure that failed, none beyond the number one run takes. The erasures come from the database that was in use before or from a
  list; the store's own tombstones are as old as the backup. "Nothing was lost" needs a reason, which the audit log keeps.
- **An erasure list** names, beside the erasures with a completed report, every key that was destroyed in the database without one: a
  restore brings that key back as well. `Samen.Kms.ErasureList.ExportWorker` stores a list outside the database on a schedule, when
  `config :samen_core, :kms_erasure_list_export` names a storage.

**What is not detected:** a disk snapshot put back in place, a dump loaded into the same database, and a backup that was taken before the
first record. The app starts, and people erased since the backup may be readable. The command belongs after every restore, detected or
not. The three values are readable by an ordinary role on Postgres 16; on a managed provider that is not verified.

## 7. Changing the master key

**A rotation** (`Samen.Kms.Rotation`, `mix samen.kms.rotation`) wraps every live key again under the current version while the app
serves. The order over a whole rotation is in `docs/runbooks/secrets-rotation.md` section 5. Its rules:

- A key is opened, wrapped, opened again and compared before it is saved, and it is saved only when its row is still the one that was
  read. A person erased meanwhile stays erased. The rows change one by one, so a run that stops leaves each key under one of two
  versions the app has, and the next run goes on.
- It is refused on a restored database: the erasures of section 6 come first.
- It is a command. Nothing rotates by itself, because the steps around it are taken by people.

**Two deploys, not one.** The new version is first added behind the current one, then put in front. An instance that does not have
the version cannot open what another instance wrapped under it.

**The two keepers.** After a rotation both keepers get the new master key, and each shows that they stored it: the command reads their
copy and opens the version's recorded check value with it, so a mistyped copy is found while the right one still exists. The copy is
stored nowhere. `kms_key_copy` holds the number of the keeper, 1 or 2, and two dates; who they are is not in the database. A version
that a key service holds has no such step. Who keeps a version is asked of the wrapper that holds it; for one the app no longer
holds, the recorded check value shows it, because only a master key of the environment makes wrap format 2. So an app that moved
to Amazon still asks both keepers to destroy the last copy of the key it left.

**Retiring a version** is refused, with every cause named, until all of this holds:

| Condition | Because |
|---|---|
| it is not the current version, and no key is wrapped under it | the app needs it |
| every older version is retired | a backup may hold the same key under the older one, so destroying this one alone ends nothing |
| both keepers have shown their copy of every version in use | the old copies are the last that open the backups |
| the declared backup retention has passed since the last key left it | every backup that needs it would be unreadable, for everybody |
| the app no longer has it | it would not start with a retired one |
| both keepers have destroyed their copy; for a key service, a person says that it has deleted the key | that is what retired means |

A keeper's copy is confirmed destroyed only when the other conditions hold. For a master key that leaked, a flag with a reason waives
the wait for the backups and nothing else; the reason is in the audit log.

**What the framework cannot check:** that a copy is destroyed, that there is no third one, and that the two keepers are two people in
two places. The command says so. What the database enforces from then on: no key is wrapped under a retired version, and a retired
version is never changed or deleted.

## 8. Moving keys between the two stores

**The import** (`Samen.Kms.Import`) moves the keys of an app from its key directory into this store. The keys stay the same, byte for
byte, so no value and no sign-in index changes. It runs in one transaction that nothing else can use a key beside: it takes the lock
every serving instance shares (`Samen.SingleNode.Lease`), the lock of the key store commands, and locks the vault and the key table
against writes. In it every key is opened, wrapped, read back from the table and compared with the directory; the erasures are copied
with their dates and ids; the binding changes; the audit event is written. One mismatch writes nothing. The directory is only read.

It is refused from a directory that the database is not bound to, for an unbound database, and while a person with live data has no
key in the directory. A dry run prints the number of changes and their digest, and the run takes them back.

**The binding.** `Samen.Kms.Binding.rebind/3` is the one function that changes the row of a bound database, and only these two moves call
it. A release configured for the key directory is refused in production after the import, as with any store that is not the
database's.

**The way back** (`Samen.Kms.Export`) is there until the import is closed. It writes the keys made since into the directory, erases in
it everybody erased since, reads the whole directory again and compares it. Then the rows become `exported`, without wrapped keys:
an erasure in the directory would otherwise leave a usable key in the table. Files do not roll back; a run that stops leaves this
store in use, and the next run goes on. A directory that is not the one imported, whose master key does not open its keys, or that
was used since is refused.

**What each direction leaves behind.**

| After | Still holds keys | Until |
|---|---|---|
| the import | the key directory, for everybody erased since: `Samen.Vault.backup_exposure/2` answers `:key_folder_open` | it is destroyed and the import closed |
| closing the import | the backups of the key directory | the declared retention, counted from the closing |
| the way back | every database backup made while this store was in use, wrapped under the master key | they expire, or every copy of the master key is destroyed |

The last line is not enforced and not detected. The file store keeps no key in a database, so the destruction oracle does not ask a
restored copy for one, and the exposure it reports counts from the erasure and speaks of the key directory. The operator is told, in
the output of the command and in step D43. The recommended window between import and closing is 7 days; `mix samen.doctor --db` shows it
while it is open. A person who joined after the import is counted as if their key had been in the directory.

**Not verified:** how a platform gives a one-off command both the volume and the database while the app is stopped.

## 9. Generated apps

`mix samen.gen.app --key-store database` makes an app on the managed store; `file` is the default. The choice is in the config, one
migration (`Samen.Kms.StoreSchema.up(__MODULE__, version: 2)`), the gate (`mix samen.verify.kms_store`), the runbook and the README. The
app has one key store in every environment: development and test use the managed store too, with the published development key that an
unset variable reads as, which a production build refuses. A `--deploy` app has no volume and no `SAMEN_KMS_KEY_DIR`.

The release of every `--deploy` app has the commands as functions: `kms_after_restore/1`, `kms_rotation/1`, `kms_import/1` and
`kms_export/1`, so an app on the file store can change to the managed one. The generator does not choose
`:kms_key_backup_retention_days`: how long backups are kept is a fact of the deployment. Until it is declared, an erasure is reported as
not complete with respect to backups, and no master key can be retired.

The drill (`docs/ci.md` §5e) runs the packaged release of such an app from its first start to the way back.

## 10. Alternatives

| Alternative | Why not |
|---|---|
| Replace the file store | An app runs on it, and its promise about backups is the stronger one. |
| A second database for the keys | One more thing to run and back up, and its backups raise the same question as the first one's. |
| Derive each key from the master key and the person's id | No key could be destroyed without destroying all of them (ADR-001 §10). |
| Rotate on a schedule | The new master key has to reach two people first, and the old one is destroyed by them. |
| Encrypt the fields under the master key directly | No erasure by key destruction at all. |
| Remove the name of the version from what is authenticated | A key could be presented as wrapped under a version that is already destroyed, and the record of what bounds its recovery would be wrong. |

## 11. Consequences

- ADR-001's requirement RQ1 (a restore cannot bring the key back) holds for the file store as written. For the managed store it is
  replaced by section 2: a bound in time, and a command after every restore.
- One app instance per database stays the rule (ADR-054). Two overlapping instances with the same keyring both work; one that lacks
  a version cannot open what is wrapped under it, answers `:unavailable`, and writes nothing.
- The key rows and the data they protect are written by one database role. Reading the database alone yields no plaintext; the role
  that owns the tables can destroy keys.
