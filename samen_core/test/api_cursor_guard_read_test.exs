defmodule Samen.Api.CursorGuardReadTest do
  @moduledoc """
  `Samen.Api.CursorGuard` as a read preparation, through real keyset reads (both cursor formats): a page whose cursors hold
  only values stored in clear is served unchanged, a stored attribute holding a token-shaped string is an ordinary value, and
  the same string at a derived position (a calculation) refuses the page with `Samen.Api.PageRefused` and one failure report
  that names no value. A cursor that cannot be read in either format is refused and reported.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Samen.Api.CursorGuard
  alias Samen.Api.PageRefused
  alias SamenCore.Support.CursorGuardFixture.Item

  setup do
    Ash.DataLayer.Ets.stop(Item)
    previous = Application.fetch_env(:ash, :keyset_signing_secret)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:ash, :keyset_signing_secret, value)
        :error -> Application.delete_env(:ash, :keyset_signing_secret)
      end
    end)

    :ok
  end

  defp seed(labels), do: for(label <- labels, do: Ash.Seed.seed!(Item, %{label: label}))
  defp page(sort), do: Item |> Ash.Query.sort(sort) |> Ash.read(page: [limit: 5], authorize?: false)

  defp format(:signed), do: Application.put_env(:ash, :keyset_signing_secret, "a signing key of at least thirty-two bytes")
  defp format(:json), do: Application.delete_env(:ash, :keyset_signing_secret)

  for format <- [:signed, :json] do
    describe "#{format} cursors" do
      setup do
        format(unquote(format))
        :ok
      end

      test "a page of clear values is served, in sort order, with the keysets Ash built" do
        seed(["Charlie", "Alpha", "Bravo"])
        assert {:ok, %Ash.Page.Keyset{results: results}} = page(label: :asc)
        assert Enum.map(results, & &1.label) == ["Alpha", "Bravo", "Charlie"]
        assert Enum.all?(results, &is_binary(&1.__metadata__.keyset))
      end

      test "a stored attribute holding a token-shaped string pages normally" do
        seed(["Alpha", Samen.Vault.generate_token()])
        assert {:ok, %Ash.Page.Keyset{results: [_, _]}} = page(label: :asc)
      end

      test "the same string at a calculation refuses the page, reports once and names no value" do
        value = Samen.Vault.generate_token()
        seed(["Alpha", value])

        log = capture_log(fn -> send(self(), {:result, page(shown: :asc)}) end)
        assert_received {:result, {:error, %Ash.Error.Invalid{errors: [%PageRefused{} = error]}}}

        refute Exception.message(error) =~ value
        refute log =~ value
        assert log =~ "read=api_cursor_guard"
        assert log =~ "cause=Samen.Api.PageRefused"
        assert length(Regex.scan(~r/read=api_cursor_guard/, log)) == 1
      end

      test "CONTROL: a page sorted by the calculation is served when no value is token-shaped" do
        seed(["Alpha", "Bravo"])
        assert {:ok, %Ash.Page.Keyset{results: [_, _]}} = page(shown: :asc)
      end
    end
  end

  test "a keyset that cannot be read in either format is refused and reported once, without its content" do
    garbage = Base.encode64(String.duplicate("z", 64))
    query = %{Ash.Query.new(Item) | sort: [label: :asc, id: :asc]}
    records = [%{__struct__: Item, __metadata__: %{keyset: garbage}}]

    prepared = CursorGuard.prepare(query, [], %{actor: nil})
    [hook] = prepared.after_action

    log = capture_log(fn -> send(self(), {:result, hook.(prepared, records)}) end)
    assert_received {:result, {:error, %PageRefused{}}}
    assert length(Regex.scan(~r/read=api_cursor_guard/, log)) == 1
    assert log =~ "cause=Samen.Api.PageRefused"
    refute log =~ "zzzz"
  end

  test "a clean page is passed on by the hook unchanged and reports nothing" do
    query = %{Ash.Query.new(Item) | sort: [label: :asc, id: :asc]}
    records = [%{__struct__: Item, __metadata__: %{}}]
    prepared = CursorGuard.prepare(query, [], %{actor: nil})
    [hook] = prepared.after_action

    log = capture_log(fn -> send(self(), {:result, hook.(prepared, records)}) end)
    assert_received {:result, {:ok, ^records}}
    refute log =~ "api_cursor_guard"
  end
end
