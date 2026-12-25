# every resource of the old code reads and writes the database it is started on
ds = Application.fetch_env!(:samen_core, :ash_domains)
out = for d <- ds, m <- Ash.Domain.Info.resources(d), function_exported?(AshPostgres.DataLayer.Info, :table, 1), AshPostgres.DataLayer.Info.table(m) do
  r = try do
    case Ash.read(m, authorize?: false) do {:ok, l} -> "ok #{length(l)}"; {:error, e} -> "FAIL " <> (Exception.message(e) |> String.slice(0, 260) |> String.replace("\n", " ")) end
  rescue e -> "RAISE " <> String.slice(Exception.message(e), 0, 200) end
  {inspect(m), r}
end
for {m, r} <- out, not String.starts_with?(r, "ok"), do: IO.puts("#{m}: #{r}")
IO.puts("read: #{Enum.count(out, fn {_, r} -> String.starts_with?(r, "ok") end)} of #{length(out)} resources")
rec = Samen.Factory.create!(Ledgerly.Vertical.Record, %{org_id: "a0000000-0000-4000-8000-000000000001", name: "made by the old code", segment: "alpha", secret: "written by the old code"}, authorize?: false)
back = Ledgerly.Vertical.Record |> Ash.get!(rec.id, authorize?: false) |> Ash.load!(:secret, authorize?: false)
IO.puts("write: " <> inspect(is_struct(back.secret)))
for r <- Ash.read!(Ledgerly.Vertical.Record, authorize?: false) do
  {:ok, v} = {:ok, try do Samen.Vault.reveal(Ash.load!(r, :secret, authorize?: false).secret, Ledgerly.Repo) rescue e -> {:raised, e.__struct__} end}
  IO.puts("#{r.name}: #{inspect(v)}")
end
