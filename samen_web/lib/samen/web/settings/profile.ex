defmodule Samen.Web.Settings.Profile do
  @moduledoc """
  The framework PROFILE self-edit engine (WS-E E5.1; ADR-029 §2.2; AC-G18-2) — the
  governed write chokepoint the settings Profile surface runs on.

  ## Self-edit routes through the SAME vault chokepoint (the masking watch-list surface)

  A profile self-edit writes the user's OWN vaulted PII (`full_name`, `emails`). It is
  NOT a new PII-write trust surface: `update/4` builds a governed `User` update
  changeset UNDER the acting scope and runs `Ash.update` — so the write travels through
  the exact `Samen.Pii.WriteGuard` + `Samen.Vault.Change` chokepoint the CRUD forms and
  the CSV import already prove:

    * **tenant plane** — the user editing their own profile is on the tenant plane, so
      `WriteGuard` permits the write and `Vault.Change` encrypts `full_name`/`emails`
      to `vt_*` at rest (plaintext nowhere in the raw row);
    * **operator plane** — an operator impersonating that user hits `WriteGuard`'s
      operator-plane refusal — they CANNOT write plaintext into the masked field
      (`{:error, changeset}` with the no-operator-plaintext-write error; the DB is
      unchanged). This is the profile entry on the six-surface masking watch-list.

  This module NEVER builds a raw insert/update, NEVER touches the vault directly, and
  has no operator-plane bypass — the guarantee is by construction (the same chokepoint,
  in the settings surface).

  ## Fields

  `full_name` (`Samen.Type.FullName`) and `emails` (`Samen.Type.Emails`) are composite
  PII casts; `handle` is a non-PII display string. The caller shapes form params into
  the composite maps the governed action casts (`%{first:, last:}` / `[%{address:}]`).
  """

  require Ash.Query

  alias Samen.Web.Mount
  alias Samen.Web.Reads.Guard

  @doc """
  Run a governed self-edit of `user_id`'s profile for `scope`. `attrs` is the
  already-shaped attribute map (`:handle`, `:full_name` as `%{first:, last:}`,
  `:emails` as `[%{address:}]`, `:language`, `:time_zone`) — only the KEYS present are updated.

  Returns `{:ok, user}` on success, or `{:error, reason}` (`:forbidden` unless the scope's actor IS
  `user_id`; `:not_found` if the user
  is not readable under the scope; an `%Ash.Changeset{}`/`%Ash.Error...{}` when the
  write is refused — an operator-plane plaintext PII write is refused HERE by
  `WriteGuard`, the DB unchanged).
  """
  def update(mount, scope, user_id, attrs) when is_binary(user_id) and is_map(attrs) do
    Guard.write(:settings_profile_update, scope, fn ->
      # The scope's actor must BE the user being edited. This module never rewrites the actor: a scope that
      # names someone else (or no user at all, like the synthetic `broker:<org>` mount actor) is refused, so a
      # caller cannot turn "edit user X" into "edit user X as X" and walk past the role-rank rule.
      # `Samen.Web.Settings.Reads.user_scope/3` builds the scope from the session-resolved identity.
      with :ok <- acting_as?(scope, user_id),
           {:ok, user} <- fetch_user(mount, scope, user_id) do
        user
        |> Ash.Changeset.for_update(:update, sanitize(attrs), scope: scope)
        |> Ash.update(scope: scope)
        |> case do
          {:ok, updated} -> {:ok, updated}
          {:error, error} -> {:error, error}
        end
      end
    end)
  end

  def update(_mount, _scope, _user_id, _attrs), do: {:error, :invalid}

  defp acting_as?(%Samen.Scope{actor: %{id: id}}, user_id) when is_binary(id) or is_atom(id) do
    if to_string(id) == user_id, do: :ok, else: {:error, :forbidden}
  end

  defp acting_as?(_scope, _user_id), do: {:error, :forbidden}

  # Read the raw row to update (scope-authorized). We update on the SAME scope the
  # actor read on — the governed changes see the acting actor at build time.
  defp fetch_user(mount, scope, user_id) do
    Mount.resource(mount, User)
    |> Ash.Query.filter(id == ^user_id)
    |> Ash.Query.limit(1)
    |> Ash.read!(scope: scope)
    |> case do
      [user | _] -> {:ok, user}
      [] -> {:error, :not_found}
    end
  end

  @doc """
  A vaulted composite as the surfaces read it: the revealed value arrives as its JSON-serialized vault form
  (`{"first":...}` / `[{"address":...}]`); decode it. A `%Samen.Masked{}`, a struct and `nil` are left untouched.
  """
  def decode_composite(%Samen.Masked{} = m), do: m

  def decode_composite(<<c, _::binary>> = v) when c in [?{, ?[] do
    case Jason.decode(v) do
      {:ok, decoded} -> decoded
      _ -> v
    end
  end

  def decode_composite(other), do: other

  @doc "The first name of a decoded `full_name` composite, or `nil`."
  def first_of(%{first: first}), do: first
  def first_of(%{"first" => first}), do: first
  def first_of(_), do: nil

  @doc "The last name of a decoded `full_name` composite, or `nil`."
  def last_of(%{last: last}), do: last
  def last_of(%{"last" => last}), do: last
  def last_of(_), do: nil

  @doc """
  The ONE strict reading of a resolved `full_name` value, shared by every surface that renders a name
  (`display_name/1`, `Samen.Web.ObjectRef.FieldValue.full_name/2`, `Samen.Web.Operator.Live.render_name/1`):

    * an opaque value (`%Samen.Masked{}`, a replay `%Samen.Replay.Placeholder{}`) -> itself: it renders its own text;
    * a `%Samen.Type.FullName{}`, or its JSON form (`{"first":..,"last":..}`) -> `"First Last"`;
    * a vault token that came back UNRESOLVED (the `vt_...` string itself) -> `nil`: never shown;
    * any other non-blank string -> itself; anything else -> `nil`.

  Never reads the vault: it only shapes what `Samen.Api.PiiResolution` already resolved.
  """
  @spec name_text(term()) :: String.t() | struct() | nil
  def name_text(%Samen.Masked{} = masked), do: masked
  def name_text(%Samen.Replay.Placeholder{} = placeholder), do: placeholder
  def name_text(%Samen.Type.FullName{first: first, last: last}), do: join_name([first, last])

  def name_text(value) when is_binary(value) do
    cond do
      String.starts_with?(value, "vt_") ->
        nil

      match?(<<?{, _::binary>>, value) ->
        case Jason.decode(value) do
          {:ok, decoded} -> join_name([first_of(decoded), last_of(decoded)])
          _ -> nil
        end

      true ->
        blank_to_nil(value)
    end
  end

  def name_text(_other), do: nil

  defp join_name(parts) do
    case Enum.filter(parts, &(is_binary(&1) and String.trim(&1) != "")) do
      [] -> nil
      kept -> Enum.join(kept, " ")
    end
  end

  defp blank_to_nil(value), do: if(String.trim(value) == "", do: nil, else: String.trim(value))

  @doc """
  How a person's name reads on a page, from a `User` the settings read layer returned (plane-resolved): see
  `name_text/1`. `nil` when the person has no name on record or it did not resolve.
  """
  @spec display_name(map() | nil) :: String.t() | struct() | nil
  def display_name(%{full_name: full_name}), do: name_text(full_name)
  def display_name(_), do: nil

  # Keep ONLY the editable profile attributes — a profile self-edit can never
  # set org_id/id/status or any other column (deny-by-default; the same posture as the
  # CSV import mapping allowlist).
  @editable [:handle, :full_name, :emails, :language, :time_zone]
  defp sanitize(attrs) do
    attrs
    |> Map.new(fn {k, v} -> {atomize(k), v} end)
    |> Map.take(@editable)
  end

  defp atomize(k) when is_atom(k), do: k
  defp atomize("handle"), do: :handle
  defp atomize("full_name"), do: :full_name
  defp atomize("emails"), do: :emails
  defp atomize("language"), do: :language
  defp atomize("time_zone"), do: :time_zone
  defp atomize(other) when is_binary(other), do: :__ignored__
end
