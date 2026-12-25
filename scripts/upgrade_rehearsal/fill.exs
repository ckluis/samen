# Fills every table of a running app through the app's own write actions, twice: for two organisations.
# Generic on purpose: it reads the resources, so it works in an app of any age. Prints one line of JSON.
defmodule Rehearsal.Fill do
  # `except` says, for a resource and the tag of an organisation, that this organisation has no such row
  def run(domains, repo, orgs, except \\ fn _, _ -> false end) do
    resources = domains |> Enum.flat_map(&Ash.Domain.Info.resources/1) |> Enum.reject(&String.starts_with?(inspect(&1), "Samen.Replay")) |> Enum.uniq() |> Enum.reject(&skip?/1)
    ids = for {org, tag} <- orgs, into: %{}, do: {tag, resources |> Enum.reject(&except.(&1, tag)) |> fill(org, tag, repo)}
    ids
  end

  defp short(r), do: r |> Module.split() |> List.last()
  defp skip?(r), do: Ash.DataLayer.data_layer(r) != AshPostgres.DataLayer or short(r) == "Version"

  defp fill(resources, org, tag, repo) do
    resources |> order() |> Enum.reduce(%{}, fn r, made ->
      id = Ecto.UUID.generate()
      required = for a <- Ash.Resource.Info.attributes(r), not a.allow_nil?, do: a.name
      attrs = attrs(r, org, tag, made) |> Enum.filter(fn {k, _} -> k in accept(r) or k in required or k in [:plan, :membership_id, :credential_id] end)
      forced = Enum.reject(attrs, fn {k, _} -> k in accept(r) end)
      action = Ash.Resource.Info.primary_action(r, :create) || Enum.find(Ash.Resource.Info.actions(r), &(&1.type == :create))

      made_row =
        if short(r) == "File", do: Samen.Files.upload(%{org_id: org, actor_id: made[{:short, "User"}]}, %{filename: "terms-#{tag}.pdf", content_type: "application/pdf", binary: "%PDF-1.4 " <> tag}, file_module: r, repo: repo, storage: Samen.Files.Storage.Local, storage_config: %{root: System.fetch_env!("REHEARSAL_FILES")}, allowed_content_types: ["application/pdf"]), else: if action && short(r) != "Org" && Enum.all?(required -- [:id, :inserted_at, :updated_at, :token_digest], &(&1 in accept(r))), do: r |> Ash.Changeset.for_create(action.name, Map.new(attrs -- forced), authorize?: false) |> Ash.Changeset.force_change_attributes(Map.new(forced)) |> Ash.Changeset.force_change_attribute(:id, id) |> Ash.create(authorize?: false),
          else: {:ok, Ash.Seed.seed!(r, attrs |> Enum.reject(fn {k, _} -> Ash.Resource.Info.attribute(r, k).type == Samen.Type.VaultField end) |> Map.new() |> then(&if(short(r) == "Org", do: Map.merge(&1, %{id: org, slug: "org-#{tag}"}), else: Map.put_new(&1, :id, id))))}

      # a rule of the action that made-up values do not meet: the row is laid as it is, when it holds nothing protected
      protected? = Enum.any?(attrs, fn {k, _} -> Ash.Resource.Info.attribute(r, k).type == Samen.Type.VaultField end)
      made_row = if match?({:error, _}, made_row) and not protected?, do: {:ok, Ash.Seed.seed!(r, attrs |> Map.new() |> Map.put_new(:id, id))}, else: made_row

      case made_row do
        {:ok, row} -> made |> Map.put(r, row.id || id) |> Map.put_new({:short, short(r)}, row.id || id)
        {:error, e} -> raise "#{inspect(r)}: #{if is_exception(e), do: Exception.message(e), else: inspect(e)}\n#{inspect(attrs)}"
      end
    end) |> Map.new(fn {{:short, k}, v} -> {k, v}; {k, v} -> {inspect(k), v} end)
  end

  defp accept(r), do: (Ash.Resource.Info.primary_action(r, :create) || %{accept: []}).accept

  # what a row points at is made first
  defp order(rs, done \\ []) do
    case Enum.split_with(rs, fn r -> Enum.all?(needs(r), &(&1 in done or &1 not in rs or &1 == r)) end) do
      {[], []} -> done
      {[], [r | rest]} -> order(rest, done ++ [r])
      {ready, rest} -> order(rest, done ++ ready)
    end
  end

  defp needs(r), do: for(%{type: :belongs_to} = b <- Ash.Resource.Info.relationships(r), do: b.destination)

  defp attrs(r, org, tag, made) do
    rel = for(%{type: :belongs_to} = b <- Ash.Resource.Info.relationships(r), do: {b.source_attribute, made[b.destination]}) |> Map.new()

    for a <- Ash.Resource.Info.attributes(r), a.name not in [:id, :inserted_at, :updated_at], not a.allow_nil? or a.name not in [:archived_at, :custom, :revoked_at, :from_plan_id, :expires_at, :agent_id], a.writable? or not a.allow_nil? or is_map_key(rel, a.name), v = value(short(r), a, org, tag, rel, made), v != nil, do: {a.name, v}
  end

  defp value(_, %{name: :org_id}, org, _, _, _), do: org
  defp value("ApiKey", %{name: n}, _, tag, _, _) when n in [:token_digest, :scopes, :minter_role, :plane] do
    case n do
      :token_digest -> :crypto.hash(:sha256, "sk_rehearsal_" <> tag) |> Base.encode16(case: :lower)
      :scopes -> %{}
      :minter_role -> :admin
      :plane -> :tenant
    end
  end
  defp value("Membership", %{name: :role}, _, _, _, _), do: :owner
  defp value(_, %{name: :status, default: d}, _, _, _, _) when not is_nil(d), do: nil
  defp value(_, %{name: n}, _, _, rel, _) when is_map_key(rel, n), do: rel[n]
  defp value(_, %{name: n}, _, _, _, made) when n in [:recipient_id, :uploaded_by_id, :owner_id, :sender_id, :requester_id, :user_id], do: made[{:short, "User"}] || Ecto.UUID.generate()
  defp value(_, %{name: :expires_at}, _, _, _, _), do: DateTime.add(DateTime.utc_now(), 30, :day)
  defp value(_, %{name: :credential_id}, _, _, _, made), do: made[{:short, "Credential"}]
  defp value(_, %{name: :url}, _, tag, _, _), do: "https://hooks.example.test/#{tag}"
  defp value(_, %{name: :currency}, _, _, _, _), do: "USD"
  defp value(_, %{name: :kind, constraints: c}, _, _, _, _), do: hd(c[:one_of] || [:new])
  defp value(s, %{name: n, type: t, constraints: c, default: d}, _, tag, _, _) do
    cond do
      c[:one_of] -> if is_nil(d), do: hd(c[:one_of]), else: nil
      t == Samen.Type.VaultField -> vault(n, tag)
      t in [Ash.Type.String, Ash.Type.CiString] -> "#{String.downcase(s)} #{n} #{tag}"
      t == Ash.Type.Integer -> 3
      t == Ash.Type.Boolean -> nil
      t in [Ash.Type.UtcDatetime, Ash.Type.UtcDatetimeUsec] -> DateTime.utc_now()
      t == Ash.Type.Map -> %{"from" => tag}
      inspect(t) =~ "Money" -> Money.new(:USD, "49.00")
      t == Ash.Type.UUID -> Ecto.UUID.generate()
      t == {:array, Ash.Type.String} -> ["a", tag]
      true -> nil
    end
  end

  defp vault(:full_name, tag), do: %Samen.Type.FullName{first: "Ada", last: "Before-#{tag}"}
  defp vault(:emails, tag), do: [%{label: "work", address: "ada-#{tag}@example.test"}]
  defp vault(:phones, _), do: [%{label: "work", number: "+1 555 0101"}]
  defp vault(n, tag) when n in [:email, :billing_email], do: "#{n}-#{tag}@example.test"
  defp vault(n, tag), do: "clear #{n} #{tag}"
end
