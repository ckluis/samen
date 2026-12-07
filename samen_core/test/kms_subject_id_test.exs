defmodule Samen.KmsSubjectIdTest do
  @moduledoc """
  A subject id names a file in the file-backed store, so every adapter accepts one only if it is a plain name:
  a non-empty text of at most 200 bytes, without `/`, `\`, a NUL byte or a leading dot, and not ending in the store's
  own suffixes (`.dek`, `.tombstone`, `.tmp`). Anything else is `{:error, :invalid_subject}` from every callback, and
  nothing is written.

  Fixture directories live under the build path.
  """
  use ExUnit.Case, async: false

  alias Samen.Kms
  alias Samen.Kms.FileBacked
  alias Samen.Kms.InMemory

  @base Path.join(Mix.Project.build_path(), "kms_subject_id_test")

  # Every id form the code base uses: record primary keys (UUIDs), the reserved purpose keys, the fleet credential
  # subjects, and the plain ids the suites use.
  @accepted [
    "6f1c2a52-9d3e-4b1a-8c77-0e5f3a9b2d41",
    "sys:bidx",
    "flt:subject:app_123",
    "flt:subject:0d5b1f0e-1111-4222-8333-444455556666",
    "flt:credential:app_123:6f1c2a52-9d3e-4b1a-8c77-0e5f3a9b2d41",
    "conf-12345",
    "a",
    "user.name",
    "with space",
    "dash-and_underscore",
    "9"
  ]

  @refused [
    "",
    "a/b",
    "/abs",
    "../escape",
    "./x",
    "..",
    ".",
    ".hidden",
    "a\\b",
    <<"a", 0, "b">>,
    "x.dek",
    "y.tombstone",
    "z.tmp",
    "a.dek.0123456789abcdef.tmp",
    String.duplicate("a", 201),
    <<0xFF, 0xFE>>,
    nil,
    42,
    :atom
  ]

  setup do
    parent = Path.join(@base, "t#{System.unique_integer([:positive])}")
    File.mkdir_p!(parent)
    dir = Path.join(parent, "keys")
    saved = Application.get_env(:samen_core, :kms_key_dir)
    Application.put_env(:samen_core, :kms_key_dir, dir)
    FileBacked.simulate_outage(false)
    unless Process.whereis(InMemory), do: InMemory.start_link()

    on_exit(fn ->
      if saved,
        do: Application.put_env(:samen_core, :kms_key_dir, saved),
        else: Application.delete_env(:samen_core, :kms_key_dir)

      File.rm_rf!(parent)
    end)

    {:ok, parent: parent, dir: dir}
  end

  defp tree(parent) do
    Path.wildcard(Path.join(parent, "**"), match_dot: true) |> Enum.sort()
  end

  test "every id form in use is accepted, and a key for it round-trips in the file store" do
    for id <- @accepted do
      assert Kms.check_subject(id) == :ok, inspect(id)
      assert Kms.valid_subject?(id)
      assert {:ok, wrapped} = FileBacked.generate_subject_key(id)
      assert {:ok, ^wrapped} = FileBacked.generate_subject_key(id)
      assert {:ok, %{state: :active}} = FileBacked.attest(id)
      assert {:ok, dek} = FileBacked.unwrap(id)
      assert byte_size(dek) == 32
    end
  end

  test "every id form the rule refuses is invalid from every callback of both adapters, and nothing is written",
       %{parent: parent, dir: dir} do
    # a key store with one live subject, so a write anywhere shows in the tree
    assert {:ok, _} = FileBacked.generate_subject_key("control-subject")
    before = tree(parent)

    for id <- @refused, adapter <- [FileBacked, InMemory] do
      label = "#{inspect(adapter)} #{inspect(id)}"
      refute Kms.valid_subject?(id), label
      assert {:error, :invalid_subject} = Kms.check_subject(id), label
      assert {:error, :invalid_subject} = adapter.generate_subject_key(id), label
      assert {:error, :invalid_subject} = adapter.unwrap(id), label
      assert {:error, :invalid_subject} = adapter.shred(id), label
      assert {:error, :invalid_subject} = adapter.attest(id), label
      assert {:error, :invalid_subject} = adapter.pseudonym(id, "control-subject"), label
      # fail closed: the key material of an id that names no file is reported as present, so no erasure
      # check can count it as destroyed
      assert adapter.key_material_present?(id) == true, label
    end

    assert tree(parent) == before
    refute File.exists?(Path.join(Path.dirname(dir), "escape.dek"))
    refute File.exists?(Path.join(dir, "escape.dek"))
  end

  test "the governed shred refuses an invalid id before the adapter is asked" do
    assert {:error, :invalid_subject} = Kms.shred("../escape")
    assert {:error, :reserved_subject} = Kms.shred("sys:bidx")
  end

  test "names that differ only by a leading dot or a path prefix never share a file", %{dir: dir} do
    assert {:ok, a} = FileBacked.generate_subject_key("x")
    assert {:error, :invalid_subject} = FileBacked.generate_subject_key("./x")
    assert {:error, :invalid_subject} = FileBacked.generate_subject_key("../x")
    assert File.ls!(Path.join(dir, "subjects")) == ["x.dek"]
    assert File.read!(Path.join([dir, "subjects", "x.dek"])) == a
  end

  test "the longest accepted id is a usable file name for key and tombstone" do
    id = String.duplicate("a", 200)
    assert {:ok, _} = FileBacked.generate_subject_key(id)
    assert {:ok, %{state: :shredded}} = FileBacked.shred(id)
    assert {:error, :shredded} = FileBacked.generate_subject_key(id)
  end
end
