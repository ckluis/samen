# A protected value of a customer whose row moved into the organisations' table: with a grant of the new release, and without one.
id = System.fetch_env!("REHEARSAL_CUSTOMER")
customer = Samen.Scopes.Billing.Customer
action = String.to_atom("reveal_" <> Samen.Info.abbrev(customer))
row = customer |> Ash.get!(id, authorize?: false) |> Ash.load!(:billing_email, authorize?: false)
{:ok, request} = Samen.Reveal.Grants.request(%{subject_id: id, requestor_id: "support-2", reason: "ticket 14", resource: inspect(customer), action: to_string(action)})
{:ok, _} = Samen.Reveal.Grants.approve(request, %{granted_by: "lead-1", window_minutes: 30})
say = fn who ->
  case Samen.Reveal.reveal(who, row.billing_email, action, customer, subject_id: id) do
    {:ok, value} -> value
    {:error, _} -> "refused"
  end
end
IO.puts("with: #{say.("support-2")}")
IO.puts("without: #{say.("support-3")}")
