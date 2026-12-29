defmodule Samen.Marketing.SendWorkerTest do
  @moduledoc """
  A single marketing email (ADR-014 §3 and §7) goes the way of a campaign's: the row is taken before the provider is called, the lists
  are read when it is about to go, and it leaves at most once.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import SamenCore.Support.MarketingEmailFixture, only: [create!: 2, template!: 1, template!: 2, subscriber!: 2, email!: 3]

  alias Samen.Marketing.Unsubscribe
  alias Samen.Scopes.Marketing.SendWorker
  alias SamenCore.Support.AnsweringMailProvider, as: Provider
  alias SamenCore.Support.MarketingEmailFixture, as: Fixture
  alias SamenCore.Support.SuiteSwitch
  alias SamenCore.Support.SuppressionFixture.{Send, Subscriber, Suppression}
  alias SamenCore.TestRepo, as: Repo

  defmodule Meanwhile do
    @moduledoc "Does something of another job's between the reading of the row and its taking."
    use Samen.Delivery.Provider
    @impl true
    def capabilities, do: [:headers]
    @impl true
    def configured?(config), do: config.meanwhile.() && true
    @impl true
    def deliver(_message, config) do
      send(config.test, :mailed)
      {:ok, %{provider_message_id: "m"}}
    end
  end

  defmodule Firms do
    @moduledoc "An app's organizations next to its memberships, which say whether one is suspended."
    use Ash.Domain, validate_config_inclusion?: false

    defmodule Org do
      @moduledoc false
      use Ash.Resource, domain: Samen.Marketing.SendWorkerTest.Firms, data_layer: Ash.DataLayer.Ets

      ets do
        private?(true)
      end

      attributes do
        attribute(:id, :uuid, primary_key?: true, allow_nil?: false, writable?: true, public?: true)
        attribute(:suspended_at, :utc_datetime, public?: true)
      end

      actions do
        defaults([:read, create: :*, update: :*])
      end
    end

    resources do
      resource(Org)
    end
  end

  setup do
    Samen.TestSandbox.shared!(Repo)
    start_supervised!(%{id: Provider, start: {Provider, :start, []}})
    before = Fixture.clear()
    on_exit(fn -> Fixture.restore(before) end)
    Fixture.configure!(Provider)
    org = Ash.UUID.generate()
    template = template!(org)
    person = subscriber!(org, "p@example.test")
    {send, args} = email!(org, person, template.id)
    %{org: org, template: template, person: person, send: send, args: args}
  end

  defp run(ctx, attempt \\ 1), do: SendWorker.perform(%Oban.Job{args: ctx.args, attempt: attempt, max_attempts: 20})
  defp row(ctx), do: Repo.get!(Send, ctx.send.id)
  defp outcome(ctx), do: ctx |> row() |> then(&{&1.status, &1.reason})
  defp set(ctx, set), do: Repo.update_all(from(s in Send, where: s.id == ^ctx.send.id), set: set)
  defp audit(ctx), do: Repo.all(from(e in Samen.AuditEvent, where: e.subject_id == ^ctx.send.id, select: {e.correlation_id, e.detail}))

  test "the job of a row carries names and ids only, and sends the email with its link", ctx do
    assert {:ok, %{args: args}} = SendWorker.queue(ctx.send, ctx.org)
    assert Map.new(args, fn {k, v} -> {to_string(k), v} end) == ctx.args

    assert run(ctx) == :ok
    assert [{"p@example.test", content}] = Provider.sent()
    assert %{subject: "News", text_body: "Hello you\n1 < 2\n" <> _, headers: [{"List-Unsubscribe", "<" <> link}, {"List-Unsubscribe-Post", _}]} = content
    token = link |> String.trim_trailing(">") |> String.replace_prefix(Fixture.base() <> "/", "")
    assert {:ok, %{send_id: id}} = Unsubscribe.verify(SamenCore.Support.SuppressionFixture, token)
    assert id == ctx.send.id
    assert %{status: :delivered, sent_at: %DateTime{}, taken_at: %DateTime{}, provider_message_id: "msg-1", reason: nil} = row(ctx)
  end

  test "the row is taken before the provider is called, and a job that runs again sends nothing", ctx do
    test = self()

    Provider.answer(fn _address, _n ->
      send(test, {:seen, outcome(ctx)})
      :ok
    end)

    assert run(ctx) == :ok
    assert_received {:seen, {:sending, nil}}
    assert run(ctx) == :ok
    assert length(Provider.sent()) == 1
  end

  test "while its organization is suspended the job waits for a quarter of an hour, and the email leaves afterwards", ctx do
    before = Application.get_env(:samen_core, Samen.Identity.ActiveMember)
    on_exit(fn -> if(before, do: Application.put_env(:samen_core, Samen.Identity.ActiveMember, before), else: Application.delete_env(:samen_core, Samen.Identity.ActiveMember)) end)
    Application.put_env(:samen_core, Samen.Identity.ActiveMember, membership: Module.concat(Firms, Membership))
    firm = Firms.Org |> Ash.Changeset.for_create(:create, %{id: ctx.org, suspended_at: DateTime.utc_now()}) |> Ash.create!()

    assert run(ctx) == {:snooze, 900}
    assert {row(ctx).status, Provider.sent()} == {:queued, []}

    firm |> Ash.Changeset.for_update(:update, %{suspended_at: nil}) |> Ash.update!()
    assert run(ctx) == :ok
    assert [{"p@example.test", _content}] = Provider.sent()
  end

  test "a provider's error ends the email, because it may have left", ctx do
    Provider.answer(fn _address, _n -> {:error, :timeout} end)
    assert run(ctx) == {:cancel, :provider_error}
    assert outcome(ctx) == {:failed, :provider_error}
    Provider.answer(fn _address, _n -> :ok end)
    assert run(ctx) == :ok
    assert length(Provider.sent()) == 1
  end

  test "a job that died with the email in the provider's hands: the next one waits, and then ends it as interrupted", ctx do
    set(ctx, status: :sending, taken_at: DateTime.utc_now())
    assert {:snooze, seconds} = run(ctx)
    assert seconds in 590..601
    assert outcome(ctx) == {:sending, nil}

    set(ctx, taken_at: DateTime.add(DateTime.utc_now(), -601))
    assert run(ctx) == {:cancel, :interrupted}
    assert outcome(ctx) == {:failed, :interrupted}
    assert Provider.sent() == []
  end

  test "a provider that asks to wait gets the email later, without a lost attempt", ctx do
    Provider.answer(fn _address, n -> if n == 1, do: {:error, {:throttled, 90}}, else: :ok end)
    assert run(ctx) == {:snooze, 90}
    assert %{status: :queued, taken_at: nil} = row(ctx)
    assert run(ctx) == :ok
    assert outcome(ctx) == {:delivered, nil}
  end

  test "without a provider the email is blocked, said once, and goes when there is one", ctx do
    Application.put_env(:samen_core, :delivery_provider, {Provider, %{configured: false}})
    assert run(ctx) == {:error, :adapter_unconfigured}
    assert run(ctx) == {:error, :adapter_unconfigured}
    assert outcome(ctx) == {:blocked, nil}
    assert audit(ctx) == [{ctx.org, "marketing.send.blocked reason=adapter_unconfigured"}]
    assert Provider.sent() == []

    Application.put_env(:samen_core, :delivery_provider, {Provider, %{}})
    assert run(ctx) == :ok
    assert outcome(ctx) == {:delivered, nil}
  end

  test "a blocked email that another job took in the meantime is left to it", ctx do
    set(ctx, status: :blocked)
    config = %{meanwhile: fn -> set(ctx, status: :sending, taken_at: DateTime.utc_now()) end, test: self()}
    Application.put_env(:samen_core, :delivery_provider, {Meanwhile, config})
    assert run(ctx) == :ok
    refute_received :mailed
    assert outcome(ctx) == {:sending, nil}

    # CONTROL: nobody took it
    set(ctx, status: :blocked, taken_at: nil)
    Application.put_env(:samen_core, :delivery_provider, {Meanwhile, %{config | meanwhile: fn -> :ok end}})
    assert run(ctx) == :ok
    assert_received :mailed
  end

  test "a person who may not be mailed any more is not, and the job is not tried again", ctx do
    entry = create!(Suppression, %{org_id: ctx.org, subscriber_id: ctx.person.id, reason: :admin_added})
    assert run(ctx) == {:cancel, :suppression_list}
    assert outcome(ctx) == {:suppressed, :suppression_list}

    Repo.delete!(entry)
    Repo.update_all(from(s in Subscriber, where: s.id == ^ctx.person.id), set: [status: :unsubscribed])
    set(ctx, status: :queued)
    assert run(ctx) == {:cancel, :unsubscribed}
    assert Provider.sent() == []

    # CONTROL
    Repo.update_all(from(s in Subscriber, where: s.id == ^ctx.person.id), set: [status: :active])
    set(ctx, status: :queued)
    assert run(ctx) == :ok
  end

  test "while Marketing is off an email fails with the reason, no provider is called, and nothing sends it later", ctx do
    SuiteSwitch.off!([:marketing])
    assert run(ctx) == {:cancel, :suite_off}
    assert {outcome(ctx), Provider.sent()} == {{:failed, :suite_off}, []}
    # one that waited for a provider
    set(ctx, status: :blocked)
    assert run(ctx) == {:cancel, :suite_off}
    assert {outcome(ctx), Provider.sent()} == {{:failed, :suite_off}, []}

    SuiteSwitch.on!()
    assert run(ctx) == :ok
    assert Provider.sent() == []

    # CONTROL: a person queues it again
    set(ctx, status: :queued)
    assert run(ctx) == :ok
    assert length(Provider.sent()) == 1
  end

  test "while Marketing is off its link still unsubscribes and a bounce is still found, so nobody is mailed again when it is on", ctx do
    assert run(ctx) == :ok
    assert [{_, %{headers: [{"List-Unsubscribe", "<" <> link}, _]}}] = Provider.sent()
    token = link |> String.trim_trailing(">") |> String.replace_prefix(Fixture.base() <> "/", "")

    SuiteSwitch.off!([:marketing])
    %{provider_message_id: receipt} = row(ctx)
    assert {:ok, %{subscriber_id: found}} = Samen.Delivery.MarketingReceiptLookup.build(Send).(receipt)
    assert found == ctx.person.id
    assert {:ok, person} = Unsubscribe.verify(SamenCore.Support.SuppressionFixture, token)
    assert Unsubscribe.confirm(SamenCore.Support.SuppressionFixture, person) == :ok

    SuiteSwitch.on!()
    assert_raise Ash.Error.Invalid, ~r/suppressed/, fn -> email!(ctx.org, ctx.person, ctx.template.id) end
    set(ctx, status: :queued)
    assert {:cancel, _reason} = run(ctx)
    assert length(Provider.sent()) == 1
  end

  test "an email that cannot be made as it should be fails with the reason", ctx do
    cases = [
      {:template_missing, nil},
      {:template_disabled, template!(ctx.org, %{enabled: false}).id},
      {:sender_not_verified, template!(ctx.org, %{from_address: "x@other.example"}).id},
      {:template_missing, template!(Ash.UUID.generate()).id}
    ]

    for {reason, template_id} <- cases do
      set(ctx, status: :queued, reason: nil, template_id: template_id)
      assert {reason, run(ctx)} == {reason, {:cancel, reason}}
      assert outcome(ctx) == {:failed, reason}
    end

    assert Provider.sent() == []
  end

  test "lists that cannot be read stop the email and not the job, until its last attempt", ctx do
    outage = fn attempt ->
      Repo.query!("ALTER TABLE sxv_consent_event RENAME TO outage")
      result = with_log(fn -> run(ctx, attempt) end) |> elem(0)
      Repo.query!("ALTER TABLE outage RENAME TO sxv_consent_event")
      result
    end

    assert {:error, _} = outage.(1)
    assert outcome(ctx) == {:queued, nil}
    assert outage.(20) == {:cancel, :gave_up}
    assert outcome(ctx) == {:failed, :gave_up}
    assert Provider.sent() == []
  end

  test "a job of a campaign's row, of another organization, or without the name of the mount touches nothing", ctx do
    set(ctx, run: 1)
    assert run(ctx) == :ok
    set(ctx, run: nil)
    assert run(%{ctx | args: %{ctx.args | "org_id" => Ash.UUID.generate()}}) == :ok
    assert run(%{ctx | args: %{ctx.args | "mount" => "Elixir.Samen.Repo"}}) == {:cancel, :unknown_mount}
    assert run(%{ctx | args: Map.delete(ctx.args, "mount")}) == {:cancel, :unknown_arguments}
    assert Provider.sent() == [] and outcome(ctx) == {:queued, nil}
    # CONTROL
    assert run(ctx) == :ok
    assert length(Provider.sent()) == 1
  end
end
