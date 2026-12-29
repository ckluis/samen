defmodule Samen.AuditChain.EventsTest do
  @moduledoc "Every name that the packages write to the audit trail or the record of protected access is one that `Samen.AuditChain.Events` holds, and no name there is unused."
  use ExUnit.Case, async: true

  alias Samen.AuditChain.Events

  # `event:` and `event_type:` in these files name something else: a notification, a workflow's trigger, a product event, a consent
  @elsewhere ~w(automation/emails.ex automation/notify.ex automation/reminder_fire.ex automation/escalation_advance.ex automation/notices.ex
    lifecycle/email_worker.ex feature_flags.ex marketing/campaign_run.ex marketing/consent.ex notifications/digest.ex scopes/calendar.ex web/chat.ex)

  @root Path.expand("../..", __DIR__)

  defp sources, do: for(app <- ~w(samen_core samen_web samen_stripe samen_kms_aws samen_anthropic), file <- Path.wildcard(Path.join(@root, "#{app}/lib/**/*.ex")), do: file)

  defp written(file) do
    {_, found} =
      file
      |> File.read!()
      |> Code.string_to_quoted!(emit_warnings: false)
      |> Macro.prewalk([], fn
        {key, name} = node, found when key in [:event, :event_type] and is_binary(name) -> {node, [name | found]}
        {{:., _, [{:__aliases__, _, _}, fun]}, _, [_, name | _]} = node, found when fun in [:audit, :record, :record_refusal] and (is_binary(name) or (is_atom(name) and name != nil)) -> {node, [to_string(name) | found]}
        {:audit, _, [_, name | _]} = node, found when is_binary(name) -> {node, [name | found]}
        node, found -> {node, found}
      end)

    # `Samen.Scopes.Identity.Audit.auth_event/2` puts `auth.` before a name that has none
    if file =~ ~r{/(auth|identity)/}, do: Enum.map(found, &if(&1 in ["system", "policy_denial"], do: &1, else: "auth." <> String.replace_prefix(&1, "auth.", ""))), else: found
  end

  test "a name that is written is in the list" do
    known = Events.all()
    assert known == Enum.uniq(known)
    assert [] == for(file <- sources(), not String.ends_with?(file, @elsewhere), name <- written(file), name not in known, uniq: true, do: {Path.relative_to(file, @root), name})
  end

  test "the search finds what each package writes" do
    found = Enum.flat_map(sources(), &written/1)
    for name <- ["auth.login", "auth.email_verified", "erasures_reapplied", "csv_export", "keys_exported", "granted", "operator_suspension"], do: assert(name in found, name)
  end

  test "a name in the list is written somewhere" do
    text = sources() |> Enum.reject(&String.ends_with?(&1, "audit_chain/events.ex")) |> Enum.map_join("\n", &File.read!/1)
    for name <- Events.all(), short = String.replace_prefix(name, "auth.", ""), do: assert(text =~ ~r/[":.]#{Regex.escape(short)}\b/, name)
  end
end
