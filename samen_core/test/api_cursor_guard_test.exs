defmodule Samen.Api.CursorGuardTest do
  @moduledoc """
  The pagination cursors of a page hold only values stored in clear. The check reads every cursor format of Ash (the JSON form,
  base64 of a JSON list; the signed form, base64 of a 32-byte MAC followed by an Erlang term; the encrypted form of Ash 3.43) and aligns each cursor's
  values with the sort the page was read with, the stable primary-key tail included.

    * a `%Samen.Masked{}` at any depth (a list, a tuple, a map value or key, another struct) is refused at any position;
    * a string in the exact vault-token grammar is refused at a position that is not a stored attribute without vault
      routing (a calculation, an aggregate, a vault-routed attribute, an unknown field) and is an ordinary value at a
      stored attribute or a primary key;
    * a cursor that cannot be aligned with the sort, or that decodes in no format, is refused; a cursor that names its record holds a primary key and is accepted.

  A refused page answers `Samen.Api.PageRefused`, which names no field and no value.
  """
  # The encrypted form is read with the secret in the application's config, which these tests set.
  use ExUnit.Case, async: false

  alias Samen.Api.CursorGuard
  alias Samen.Api.PageRefused
  alias SamenCore.Support.Clinical.Patient

  @id "6f1c2c1e-6b1d-4f3a-9a53-0d9b8f2a4e11"

  defp json_cursor(values), do: Base.encode64(Jason.encode!(values))

  defp signed_cursor(values) do
    bytes = :erlang.term_to_binary(values)
    Base.encode64(:crypto.mac(:hmac, :sha256, "a signing key of at least thirty-two bytes", bytes) <> bytes)
  end

  @secret "a signing key of at least thirty-two bytes"

  defp encrypted_cursor(term, secret \\ @secret) do
    key = :crypto.mac(:hmac, :sha256, secret, "ash keyset encryption")
    nonce = :crypto.strong_rand_bytes(12)
    {encrypted, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, :erlang.term_to_binary(term), "ash keyset", true)
    Base.encode64("AKE1" <> nonce <> tag <> encrypted)
  end

  setup do
    previous = Application.fetch_env(:ash, :keyset_signing_secret)
    Application.put_env(:ash, :keyset_signing_secret, @secret)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:ash, :keyset_signing_secret, value)
        :error -> Application.delete_env(:ash, :keyset_signing_secret)
      end
    end)
  end

  defp masked, do: %Samen.Masked{token: Samen.Vault.generate_token(), label: :dob}
  defp token, do: Samen.Vault.generate_token()

  defp record(keyset), do: %{__struct__: Patient, __metadata__: %{keyset: keyset}}

  # The query a keyset page was read with: the caller's sort and the primary-key tail Ash appends.
  defp query(sort), do: %{Ash.Query.new(Patient) | sort: sort}

  defp check(sort, cursors), do: CursorGuard.check(query(sort), Enum.map(cursors, &record/1))

  defp refused?(sort, cursor), do: match?({:error, %PageRefused{}}, check(sort, [cursor]))

  @clear_sort [job_title: :asc, id: :asc]

  for {format, encode} <- [json: :json_cursor, signed: :signed_cursor, encrypted: :encrypted_cursor] do
    describe "the #{format} cursor form: values" do
      test "clear values are accepted" do
        assert :ok = check(@clear_sort, [unquote(encode)(["Alpha", @id])])
        assert :ok = check(@clear_sort, [unquote(encode)([nil, @id])])
      end

      test "a vault-token-shaped string at a stored attribute and at the primary key is an ordinary value" do
        assert :ok = check(@clear_sort, [unquote(encode)([token(), @id])])
        assert :ok = check(@clear_sort, [unquote(encode)(["Alpha", token()])])
      end

      test "a vault-token-shaped string at a vault-routed attribute is refused" do
        assert refused?([dob: :asc, id: :asc], unquote(encode)([token(), @id]))
      end

      test "a vault-token-shaped string at a calculation, an aggregate or an unknown field is refused" do
        calculation = %Ash.Query.Calculation{name: :derived, calc_name: :derived}
        aggregate = %Ash.Query.Aggregate{name: :derived_total, kind: :count}

        for sort <- [
              [{calculation, :asc}, {:id, :asc}],
              [{aggregate, :asc}, {:id, :asc}],
              [no_such_field: :asc, id: :asc],
              [{:no_such_field, :asc}, {:id, :asc}]
            ] do
          assert refused?(sort, unquote(encode)([token(), @id]))
        end
      end

      test "a vault-token-shaped string in a list at a derived position is refused" do
        assert refused?([no_such_field: :asc, id: :asc], unquote(encode)([["a", token()], @id]))
      end

      test "a string that only starts with the token prefix is accepted at a derived position" do
        assert :ok = check([no_such_field: :asc, id: :asc], [unquote(encode)(["vt_alpha", @id])])
        assert :ok = check([no_such_field: :asc, id: :asc], [unquote(encode)(["vt_" <> String.duplicate("a", 31), @id])])
      end

      test "a cursor with more or fewer values than the sort has cannot be aligned and is refused" do
        assert refused?(@clear_sort, unquote(encode)(["Alpha"]))
        assert refused?(@clear_sort, unquote(encode)(["Alpha", @id, "extra"]))
      end
    end
  end

  describe "the signed cursor form: terms" do
    test "a masked value is refused at every position, a stored attribute and the primary key included" do
      assert refused?(@clear_sort, signed_cursor([masked(), @id]))
      assert refused?(@clear_sort, signed_cursor(["Alpha", masked()]))
      assert refused?([dob: :asc, id: :asc], signed_cursor([masked(), @id]))
    end

    test "a masked value nested in a list, a tuple, a map value, a map key or another struct is refused" do
      for nested <- [
            [1, [masked()]],
            {:ok, masked()},
            %{"a" => masked()},
            %{masked() => "a"},
            %{__struct__: URI, host: masked()}
          ] do
        assert refused?(@clear_sort, signed_cursor([nested, @id]))
      end
    end

    test "terms that are not lists of plain values are read: dates, decimals, nil and tuples are accepted" do
      assert :ok = check(@clear_sort, [signed_cursor([{:a, ~D[2026-01-02]}, @id])])
      assert :ok = check(@clear_sort, [signed_cursor([Decimal.new("1.5"), @id])])
    end
  end

  describe "what is not a refusal" do
    test "a record without a cursor is accepted" do
      assert :ok = CursorGuard.check(query(@clear_sort), [%{__struct__: Patient, __metadata__: %{}}])
      assert :ok = CursorGuard.check(query(@clear_sort), [%{__struct__: Patient, __metadata__: %{keyset: nil}}])
      assert :ok = CursorGuard.check(query(@clear_sort), [])
    end
  end

  test "the values of an encrypted cursor are checked like those of a signed one" do
    assert :ok = check([dob: :asc, id: :asc], [encrypted_cursor([~D[1990-01-02], @id])])
    assert refused?([dob: :asc, id: :asc], encrypted_cursor([token(), @id]))
  end

  describe "a cursor that names its record" do
    test "holds a primary key and is accepted at any sort, in the JSON and the encrypted form" do
      for sort <- [@clear_sort, [dob: :asc, id: :asc]] do
        assert :ok = check(sort, [json_cursor(%{"ref" => [@id]})])
        assert :ok = check(sort, [encrypted_cursor({:ref, [@id]})])
      end
    end

    test "is refused with a masked value in it, or with anything beside the key" do
      assert refused?(@clear_sort, encrypted_cursor({:ref, [masked()]}))
      assert refused?(@clear_sort, encrypted_cursor({:ref, "no list"}))
      assert refused?(@clear_sort, json_cursor(%{"ref" => "no list"}))
      assert refused?(@clear_sort, json_cursor(%{"ref" => [@id], "more" => token()}))
    end
  end

  describe "what is refused when it cannot be shown clean" do
    test "a cursor that is in no format" do
      assert refused?(@clear_sort, "not base64 at all")
      assert refused?(@clear_sort, Base.encode64("short"))
      assert refused?(@clear_sort, Base.encode64(String.duplicate("x", 64)))
    end

    test "a signed cursor whose term is not a list of the sort's values" do
      assert refused?(@clear_sort, signed_cursor(%{"a" => "b"}))
      assert refused?(@clear_sort, signed_cursor("not a list"))
    end

    test "an encrypted cursor made with another secret, or read by an app without one" do
      assert refused?(@clear_sort, encrypted_cursor(["Alpha", @id], "another secret of at least thirty-two bytes"))

      Application.delete_env(:ash, :keyset_signing_secret)
      assert refused?(@clear_sort, encrypted_cursor(["Alpha", @id]))
    end

    test "an encrypted cursor whose term is not a list of the sort's values" do
      assert refused?(@clear_sort, encrypted_cursor(%{"a" => "b"}))
      assert refused?(@clear_sort, encrypted_cursor("not a list"))
    end

    test "one refused record among clean ones refuses the page" do
      clean = json_cursor(["Alpha", @id])
      derived = [no_such_field: :asc, id: :asc]
      assert {:error, %PageRefused{}} = check(derived, [clean, json_cursor([token(), @id]), clean])
    end

    test "the refusal names no field and carries no value" do
      value = token()
      {:error, error} = check([no_such_field: :asc, id: :asc], [json_cursor([value, @id])])
      refute inspect(error) =~ value
      refute Exception.message(error) =~ value
      refute Exception.message(error) =~ "no_such_field"
    end
  end
end
