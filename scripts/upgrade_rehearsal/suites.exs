# What an app with labels, contacts, pages and conversations does with them, before and after they became domains of the framework
# (suites.py). The release it runs in says which modules it has: its own, or the framework's. Prints one line of JSON.
%{"do" => task, "org" => org} = given = "REHEARSAL_SUITES" |> System.fetch_env!() |> Jason.decode!()
listed = Application.fetch_env!(:samen_core, :host_domains)
module = fn scope, name -> Enum.find_value([Module.concat(Samen.Scopes, scope), Module.concat(Ledgerly, scope)], &(&1 in listed && Module.concat(&1, name))) end
actor = fn plane -> %{id: Ash.UUID.generate(), org_id: org, role: :admin, kind: plane, plane: plane} end
create = fn {scope, name}, attrs -> module.(scope, name) |> Ash.Changeset.for_create(:create, Map.put(attrs, :org_id, org), actor: actor.(:tenant)) |> Ash.create!() end

read = fn {scope, name}, id, fields, plane ->
  resource = module.(scope, name)
  row = resource |> Ash.Query.ensure_selected(fields) |> Ash.Query.do_filter(id: id) |> Ash.read_one!(actor: actor.(:tenant))
  [row] |> Samen.Api.PiiResolution.resolve(resource, actor.(plane), repo: Ledgerly.Repo) |> hd()
end

answer =
  case task do
    "write" ->
      name = given["name"]
      company = create.({:Crm, :Company}, %{name: "Company #{name}"})
      person = create.({:Crm, :Person}, %{display_name: "Contact #{name}", full_name: %{first: "Ana", last: "Rivera #{name}"}, company_id: company.id})
      tag = create.({:Tags, :Tag}, %{name: "label #{name}"})
      tagging = create.({:Tags, :Tagging}, %{tag_id: tag.id, subject_key: "crm.person", subject_id: person.id})
      page = create.({:Cms, :Page}, %{title: "First #{name}"})
      page |> Ash.Changeset.for_update(:update, %{title: "Second #{name}"}, actor: actor.(:tenant)) |> Ash.update!()
      thread = create.({:Chat, :ChatThread}, %{subject: "Subject #{name}"})
      member = create.({:Chat, :ChatParticipant}, %{thread_id: thread.id, principal_id: Ash.UUID.generate(), handle: "Desk", full_name: "Rosa Lima #{name}"})
      message = create.({:Chat, :ChatMessage}, %{thread_id: thread.id, participant_id: member.id, body: "Call me, #{name}"})
      %{name: name, person: person.id, tag: tag.id, tagging: tagging.id, page: page.id, thread: thread.id, member: member.id, message: message.id}

    "read" ->
      for set <- given["sets"], into: %{} do
        name = set["name"]
        clear = fn scope, resource, id, field, want -> {scope, resource} |> read.(set[id], [field], :tenant) |> Map.fetch!(field) |> inspect() =~ want end
        withheld = fn scope, resource, id, field -> match?(%Ash.ForbiddenField{}, {scope, resource} |> read.(set[id], [field], :operator) |> Map.fetch!(field)) end
        history = module.(:Cms, :"Page.Version") |> Ash.Query.do_filter(version_source_id: set["page"]) |> Ash.Query.sort(version_inserted_at: :asc) |> Ash.read!(actor: actor.(:tenant))

        seen = [
          contact: clear.(:Crm, :Person, "person", :full_name, "Rivera #{name}"),
          contact_withheld: withheld.(:Crm, :Person, "person", :full_name),
          label: read.({:Tags, :Tag}, set["tag"], [:name], :tenant).name == "label #{name}",
          labelled: read.({:Tags, :Tagging}, set["tagging"], [:subject_id], :tenant).subject_id == set["person"],
          page: read.({:Cms, :Page}, set["page"], [:title], :tenant).title == "Second #{name}",
          history: Enum.map(history, & &1.changes["title"]) == ["First #{name}", "Second #{name}"],
          conversation: read.({:Chat, :ChatThread}, set["thread"], [:subject], :tenant).subject == "Subject #{name}",
          member: clear.(:Chat, :ChatParticipant, "member", :full_name, "Rosa Lima #{name}"),
          member_withheld: withheld.(:Chat, :ChatParticipant, "member", :full_name),
          message: clear.(:Chat, :ChatMessage, "message", :body, "Call me, #{name}"),
          message_withheld: withheld.(:Chat, :ChatMessage, "message", :body)
        ]

        case for({what, false} <- seen, do: what) do
          [] -> {name, "as written"}
          wrong -> {name, "not as written: #{inspect(wrong)}"}
        end
      end

    "document" ->
      doc = create.({:Docs, :Doc}, %{title: "Terms", secure_body: "For Ana Rivera"})
      true = {:Docs, :Doc} |> read.(doc.id, [:secure_body], :tenant) |> Map.fetch!(:secure_body) |> inspect() =~ "Rivera"
      %Ash.ForbiddenField{} = read.({:Docs, :Doc}, doc.id, [:secure_body], :operator).secure_body
      %{documents: length(Ash.read!(Samen.Scopes.Docs.Doc, actor: actor.(:tenant)))}
  end

IO.puts("JSON " <> Jason.encode!(answer))
