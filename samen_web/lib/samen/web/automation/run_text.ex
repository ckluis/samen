defmodule Samen.Web.Automation.RunText do
  @moduledoc """
  The words the run pages use for states, steps, outcomes and refusals. Titles and labels are the author's own; where there are
  none, the words come from the closed lists of the engine. An address of a webhook is worded by its host alone.
  """

  alias Samen.Catalog.Meaning

  @states %{
    queued: {"mut", "Queued"},
    running: {"info", "Running"},
    waiting: {"warn", "Waiting"},
    succeeded: {"ok", "Finished"},
    failed: {"bad", "Failed"},
    skipped: {"mut", "Skipped"},
    cancelled: {"mut", "Cancelled"}
  }

  @kinds %{"actions" => "Actions", "condition" => "Condition", "wait" => "Wait", "person" => "Decision", "email" => "Email"}
  @email %{"sent" => "Sent", "replied" => "The contact had replied", "refused" => "Not sent: the contact may not get it", "unknown" => "Not known whether it arrived"}

  @doc "The pill of a run: its variant and its word. A held run says so."
  @spec state(map()) :: {String.t(), String.t()}
  def state(%{held_at: %DateTime{}, state: state}) when state in [:running, :waiting], do: {"bad", "Held"}
  def state(%{state: state}), do: Map.get(@states, state, {"mut", "Unknown"})

  @doc "What a step is called: its title, else what it is."
  @spec step([map()], String.t() | nil) :: String.t()
  def step(_steps, nil), do: "The end"

  def step(steps, key) do
    case Enum.find(steps, &(&1["key"] == key)) do
      %{"title" => title} when is_binary(title) and title != "" -> title
      %{"kind" => kind} -> Map.get(@kinds, kind, "Step") <> " " <> to_string(Enum.find_index(steps, &(&1["key"] == key)) + 1)
      nil -> "A step"
    end
  end

  @doc "What an outcome of a step is called: its label, else its key in words."
  @spec outcome([map()], String.t() | nil, String.t()) :: String.t()
  def outcome(steps, step, key) do
    with %{"outcomes" => outcomes} when is_list(outcomes) <- Enum.find(steps, &(&1["key"] == step)),
         %{"label" => label} when is_binary(label) and label != "" <- Enum.find(outcomes, &(&1["key"] == key)) do
      label
    else
      _ -> of_kind(Enum.find(steps, &(&1["key"] == step)), key)
    end
  end

  defp of_kind(%{"kind" => "email"}, key), do: @email[key] || outcome(key)
  defp of_kind(%{"kind" => "wait", "config" => %{"event" => "replied"}}, "done"), do: "The contact replied"
  defp of_kind(_step, key), do: outcome(key)

  defp outcome("ok"), do: "Done"
  defp outcome("timeout"), do: "The time limit passed"
  defp outcome("cancel"), do: "Cancelled"
  defp outcome(key), do: Meaning.humanize(key)

  @doc "An action of a step, in words. A webhook names the host it sends to."
  @spec action(map()) :: String.t()
  def action(%{"kind" => "webhook"} = action), do: "Webhook to " <> (host(action) || "its address")
  def action(%{"kind" => kind}), do: Meaning.humanize(kind)
  def action(_none), do: "An action"

  defp host(%{"url_host" => host}) when is_binary(host), do: host
  # A definition pinned by an earlier release holds the address.
  defp host(%{"url" => url}) when is_binary(url), do: with({:ok, %URI{host: host}} <- URI.new(url), do: host, else: (_ -> nil))
  defp host(_none), do: nil

  @doc "Why a run failed or was skipped, in words; `nil` when there is no reason."
  @spec reason(atom() | nil) :: String.t() | nil
  def reason(nil), do: nil
  def reason(:conditions_unmet), do: "The conditions of the workflow were not met."
  def reason(:killed), do: "The workflow was paused or stopped."
  def reason(:owner_unavailable), do: "The owner of the workflow is no active member any more."
  def reason(:already_open), do: "A run of this workflow for the same record was open already."
  def reason(:too_many_open_runs), do: "Too many runs were open."
  def reason(:no_subject_record), do: "The record is gone."
  def reason(kind), do: Meaning.humanize(kind) <> "."

  @doc "Who a decision is asked of."
  @spec asked(map(), String.t() | struct() | nil) :: [term()]
  def asked(%{assignee_role: role}, _name) when not is_nil(role), do: [role(role)]
  def asked(%{assignee_id: id}, name) when not is_nil(id), do: [name || "one person"]
  def asked(_nobody, _name), do: ["somebody"]

  defp role(:member), do: "any member"
  defp role(:admin), do: "an admin"
  defp role(:owner), do: "an owner"

  @doc "The words for a refusal of a decision (`Samen.Automation.Decide`). `:already_decided` is worded by who did."
  @spec refusal(atom()) :: String.t()
  def refusal(:forbidden), do: "You cannot take this decision. Nothing was changed."
  def refusal(:not_found), do: "This run is not there any more."
  def refusal(:unknown_choice), do: "That is not a choice of this step. Nothing was changed."
  def refusal(:too_late), do: "The time limit has passed. Nothing was changed."
  def refusal(:held), do: "The workflow is stopped, so nobody can decide now. Nothing was changed."
  def refusal(:second_person), do: "You made this choice already. Somebody else has to confirm it."
  def refusal(:note_too_early), do: "Leave the note empty: the person who confirms this choice writes it. Nothing was changed."
  def refusal(:invalid_note), do: "The note is too long: at most 2,000 characters. Nothing was changed."
  def refusal(:not_configured), do: "This app is not set up for this decision. Nothing was changed."
  def refusal(_unavailable), do: "That could not be done right now. Nothing was changed; try again."

  @doc "The words for a refused cancel or release (`Samen.Automation.Runs`)."
  @spec run_refusal(term()) :: String.t()
  def run_refusal(:forbidden), do: "Only an admin can do this. Nothing was changed."
  def run_refusal(:finished), do: "This run has ended already."
  def run_refusal({cancelled, left}), do: "#{cancelled} runs were cancelled, #{left} could not be. Try again."
  def run_refusal(reason), do: refusal(reason)
end
