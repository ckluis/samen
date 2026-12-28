defmodule Samen.Scopes.Outreach do
  @moduledoc """
  The **Outreach** universal scope (spec §I2 CRM sequences actually send, T75).
  Ships as a **library-authored blueprint** (ADR-004), same shape as
  `Samen.Scopes.Mailbox`: `use`-ing this module inside a host's Ash domain expands
  into three host-owned resources in the host's namespace, each a normal
  `use Samen.Resource` with the host's `otp_app`, `repo`, and `domain`.

  This module is the framework's own domain of the scope, a suite (`Samen.Suite`, ADR-058): it holds
  `Samen.Scopes.Outreach.{Sequence, Enrollment, StepSend}`, compiled on the app's repo and with the app's table names. They do nothing until the app lists the domain:

      config :samen_core, :host_domains, [MyApp.Records, Samen.Scopes.Outreach]

  and the step of the framework schema that moves its tables (`Samen.Schema.V07`) has run. An app that has the tables from a mount of
  its own says so:

      config :samen_core, Samen.Scopes.Outreach, adopted_from: MyApp.Outreach, prefixes: [sequence: "abc", enrollment: "abd", step_send: "abe"]

  A mount in an app's own domain, the older form, stays valid and is what the rest of this text describes.

  It writes to the contacts of `Samen.Scopes.Crm`, so an app that lists this domain lists that one too; an app whose contacts are a resource of its own keeps its own mount.

  ## Resources

    * **`Sequence`** — a workflow that members may enroll contacts in (`Samen.Sequences.Door`).
    * **`StepSend`** — one email to a contact and what became of it
      (`:queued | :handed_to_provider | :delivered | :blocked | :suppressed | :failed | :skipped`).
    * **`Enrollment`** — a contact who went through a sequence before workflows sent its emails. A record of the past; nothing makes one now.

  The emails are steps of a workflow (`Samen.Automation.Steps`), so the app lists the Automation scope too. They go through the same
  `Samen.Delivery.Chokepoint` as every other email, and the workflow knows of a reply when the app reads replies: `config :samen_core,
  Samen.Sequences.ReplyCheck, module: Samen.Sequences.MailboxReplyCheck`, which reads the messages of the Mailbox scope.

  ## Mounting the Outreach scope (the host side)

      defmodule Demo.Outreach do
        use Ash.Domain, validate_config_inclusion?: false

        use Samen.Scopes.Outreach,
          otp_app: :demo,
          repo: Demo.Repo,
          namespace: Demo.Outreach,
          contact: Demo.Crm.Person,
          abbrevs: %{sequence: "dqs", enrollment: "dqe", step_send: "dqt"}
      end

  `contact:` is the resource of the people the emails go to, with the vaulted field `emails`: the CRM scope's `Person`. An email is sent to
  the address it holds at that moment (`Samen.Sequences.Contact`). Without `contact:` no workflow can have an `email` step.

  Each email carries a link to unsubscribe, so the app also mounts its page and names the path (ADR-014 §8):

      samen_unsubscribe_routes(Demo.Outreach, path: "/unsubscribe/contact")
      config :samen_core, Samen.Marketing.Unsubscribe, paths: %{Demo.Outreach => "/unsubscribe/contact"}

  ## Abbrevs (permanent, registry-checked)

  No scope-default (mirrors Mailbox/Views/Docs/Tags): `abbrevs:` is REQUIRED and
  every host takes fresh allocator-proposed abbrevs reserved via
  `mix samen.abbrev.reserve` (ADR-023 — the macro does NOT invent abbrevs):

    * `SamenCore.Support.OutreachFixture.Sequence`   → `sos`
    * `SamenCore.Support.OutreachFixture.Enrollment` → `soe`
    * `SamenCore.Support.OutreachFixture.StepSend`   → `sso`
  """

  use Ash.Domain, validate_config_inclusion?: false

  use Samen.Suite,
    blueprint: Samen.Scopes.Outreach.Blueprint,
    resources: [sequence: "qaj", enrollment: "qak", step_send: "qal"],
    linked: [crm: Samen.Scopes.Crm]

  @doc false
  def default_abbrevs, do: Map.new(__samen_suite__().defaults)

  defmacro __using__(opts) do
    otp_app = Keyword.fetch!(opts, :otp_app) |> Macro.expand(__CALLER__)
    repo = Keyword.fetch!(opts, :repo) |> Macro.expand(__CALLER__)
    namespace = Keyword.fetch!(opts, :namespace) |> Macro.expand(__CALLER__)
    domain = __CALLER__.module

    # A name only: the domain does not depend on the contacts' resource at compile time.
    contact = opts |> Keyword.get(:contact) |> Macro.expand(%{__CALLER__ | function: {:__outreach__, 0}})
    abbrevs = resolve_abbrevs(Keyword.fetch!(opts, :abbrevs), __CALLER__)

    sequence_mod = Module.concat(namespace, Sequence)
    enrollment_mod = Module.concat(namespace, Enrollment)
    step_send_mod = Module.concat(namespace, StepSend)

    quote do
      require Samen.Scopes.Outreach.Blueprint

      # What a job or a link that carries only this module's name finds the resources by (`Samen.Sequences.Mount`).
      @doc false
      def __outreach__ do
        %{
          repo: unquote(repo),
          sequence: unquote(sequence_mod),
          enrollment: unquote(enrollment_mod),
          step_send: unquote(step_send_mod),
          contact: unquote(contact)
        }
      end

      resources do
        resource(unquote(sequence_mod))
        resource(unquote(enrollment_mod))
        resource(unquote(step_send_mod))
      end

      Samen.Scopes.Outreach.Blueprint.define_sequence(
        unquote(sequence_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.sequence)
      )

      Samen.Scopes.Outreach.Blueprint.define_enrollment(
        unquote(enrollment_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.enrollment),
        unquote(sequence_mod)
      )

      Samen.Scopes.Outreach.Blueprint.define_step_send(
        unquote(step_send_mod),
        unquote(otp_app),
        unquote(domain),
        unquote(repo),
        unquote(abbrevs.step_send),
        unquote(enrollment_mod)
      )
    end
  end

  # No scope-default: `abbrevs:` is REQUIRED (mirrors Mailbox/Views/Docs/Tags).
  defp resolve_abbrevs({:%{}, _, pairs}, caller) do
    Map.new(pairs, fn {k, v} -> {Macro.expand(k, caller), Macro.expand(v, caller)} end)
  end

  defp resolve_abbrevs(other, _caller) do
    raise ArgumentError,
          "use Samen.Scopes.Outreach, abbrevs: must be a compile-time map literal " <>
            "(%{sequence: \"sos\", enrollment: \"soe\", step_send: \"sso\"}). " <>
            "Got: #{Macro.to_string(other)}"
  end
end
