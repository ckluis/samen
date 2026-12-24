# samen_kms_aws

Amazon's key service (AWS KMS) as the master key of the managed key store (`Samen.Kms.DatabaseBacked`, ADR-057). Each person's key
stays in the app's database, wrapped. With this package it is wrapped by a KMS key that never leaves Amazon, instead of a master key
that two people keep.

**Not yet run against AWS.** The package is written after Amazon's documentation and tested against a stand-in on the same machine.
The stand-in checks the signature, the key, the encryption context and the ciphertext, and answers with the documented errors. It
does not know key policies, quotas or anything the documentation leaves out. Run the smoke test below with your own account first.

The normal path is the two keepers (`Samen.Kms.Wrapper.Local`). This package is for an app that runs beside an AWS account anyway.

## Set it up

1. In KMS, create a **symmetric** key for **encrypt and decrypt**. Give the app's role `kms:Encrypt` and `kms:Decrypt` on this key and
   nothing else. `kms:ScheduleKeyDeletion` and `kms:DisableKey` belong to a person, not to the app: whoever deletes the key makes
   every protected field unreadable.
2. Add the package beside `samen_core` in `mix.exs`, from the same place: `{:samen_kms_aws, path: "<samen>/samen_kms_aws"}`.
3. Name the wrapper in the config: `config :samen_core, :kms_wrapper, SamenKmsAws.Wrapper`.
4. Set the environment of the app:

| Variable | Holds |
|---|---|
| `SAMEN_KMS_AWS_KEYS` | `aws1:arn:aws:kms:REGION:ACCOUNT:key/ID`. Several are separated by commas, the current one first. The ARN of a key, not of an alias. |
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | the credentials of that role |
| `AWS_SESSION_TOKEN` | for temporary credentials |

Temporary credentials expire. An app whose platform hands out a role names a function that returns the current ones; the package does
not ask a machine's or a container's metadata address itself:

```elixir
config :samen_kms_aws, :credentials, {MyApp.AwsRole, :credentials, []}
# {:ok, %{access_key_id: id, secret_access_key: secret, session_token: token_or_nil}}
```

`config :samen_kms_aws, :endpoint, "https://..."` sends the requests to a private endpoint. It must use https.

## Try it with your account

```
SAMEN_KMS_AWS_LIVE=1 mix samen.smoke.kms_aws
```

It wraps and opens a throwaway key under each configured KMS key, and ends with `PASSED`, `SKIPPED` or `FAILED` and the reason. No CI step runs it.

## Move from the keepers to Amazon, and back

Both can be in use at once. The first of the list wraps new keys, and each opens what was wrapped under its own versions:

```elixir
config :samen_core, :kms_wrapper, [SamenKmsAws.Wrapper, Samen.Kms.Wrapper.Local]
```

A move is a rotation. `docs/runbooks/secrets-rotation.md` section 5 has the steps, in both directions.

## What to know before you choose it

- **Amazon has to answer.** Every read of a protected value is one request, and so is every write for a new person. No key is kept
  between two reads. While Amazon does not answer, protected values are not readable and the app does not start.
- **A lost KMS key is a lost database.** KMS deletes a key 7 to 30 days after a person schedules it. Until then the deletion can be cancelled.
- **Erasure is the same as with keepers.** An erased person's wrapped key is gone from the running database at once and from the
  backups when they expire.
- **What Amazon's log shows.** Each request carries the name of the version and a hash of the subject's id, never the id, and
  CloudTrail records both.
- **Yearly rotation inside KMS** needs nothing here: Amazon opens what older key material wrapped.
- **Nothing is logged** by this package, and no error carries a credential or a key. Finch, the HTTP client, sends telemetry events that
  hold the whole request. Do not attach a handler to `[:finch, :request, _]` that writes them down.

## Errors

Unconfigured, every call answers `{:error, :not_configured}`. The other causes, such as `:aws_access_denied`, `:aws_key_not_usable` and
`:aws_unavailable`, are explained by `SamenKmsAws.Wrapper.describe/1`, and a refused start prints that explanation.

## Tests

`cd samen_kms_aws && mix test`. They ask 127.0.0.1 and nothing else.
