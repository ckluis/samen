# Security Policy

## Reporting a vulnerability

**Please do not open a public issue for security vulnerabilities.**

Report privately through GitHub's
[private vulnerability reporting](https://github.com/ckluis/samen/security/advisories/new)
(the repository **Security** tab → *"Report a vulnerability"*). If that channel is
unavailable, email **ckluis@gmail.com** with the details and a way to reach you.

Expect a best-effort acknowledgement within a few days. Samen is a small, solo-maintained
foundry (see the authorship note in the [README](README.md)), so response times are
best-effort, not contractual.

## Supported versions

Only the newest minor release and `main` receive security fixes; there are no backports. An
earlier release gets them by an upgrade, which within 1.x keeps what
[compatibility.md](docs/compatibility.md) names.

## Scope

Samen is a **foundry / substrate**, not a hosted service — this project operates no
production deployment. Reports about the framework's governance guarantees are especially
welcome, since those are the load-bearing claims:

- PII masking by default across both planes (tenant + operator);
- the vault, per-subject KMS keys, and crypto-shred / destruction oracle;
- two-plane isolation and masked impersonation;
- the hash-chained, append-only audit log.

Please note what is **by design, not a vulnerability**: several adapters ship as documented
**fail-honest skeletons** (SMTP delivery, S3 file storage, the S3 anchor of the audit log), and the others (Postmark, SES and Resend
mail, Stripe billing, AWS KMS, Anthropic) do nothing until a host configures them. An unconfigured
adapter deliberately does no real work — it returns `{:error, :not_configured}` or a clearly
labeled no-op rather than a false success. Samen ships a
self-serve identity spine (registration, email verification, password sign-in, password reset,
sessions, team invitations, TOTP two-factor with recovery codes, and OIDC sign-in that honors
TOTP step-up), emitted into a generated app; it is in scope here. What stays with the host is
the choice of identity provider for OIDC and the email delivery adapter that sends verification
and reset mail (an unconfigured adapter answers `{:error, :not_configured}`).
