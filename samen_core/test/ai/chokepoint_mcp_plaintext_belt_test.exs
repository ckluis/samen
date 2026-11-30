defmodule Samen.AI.BeltAllowGrant do
  @moduledoc false
  @behaviour Samen.Reveal.Grant
  @impl true
  def granted?(_context), do: true
end

defmodule Samen.AI.BeltVault do
  @moduledoc false
  # MUST match @granted in the test module below.
  def reveal(%Samen.Masked{}, _repo, _opts), do: {:ok, "canary-belt-granted-7p6o5i@leak.example"}
end

defmodule Samen.AI.ChokepointMcpPlaintextBeltTest do
  @moduledoc """
  The belt behind the egress resolver: an `:mcp` or `:embed` seal refuses a vault-routed field that holds a plain
  binary, whatever put it there. The resolver masks every `%Masked{}`; a value that reached the binding already
  decrypted (a read that resolved it in clear) is the one shape the resolver cannot mask, so the seal refuses it
  rather than pass it through.
  """
  use ExUnit.Case, async: true
  use Samen.MaskingCase

  alias Samen.AI.Chokepoint
  alias Samen.Masked

  @res SamenCore.Support.RevealDomain.RevealPerson
  @canary "canary-belt-4k3j2h@leak.example"
  @granted "canary-belt-granted-7p6o5i@leak.example"
  @vt_token "vt_" <> String.duplicate("b", 32)

  setup do
    field = @res |> Samen.Pii.Info.pii_attributes() |> Enum.at(0) |> Map.get(:name)
    id = "22222222-2222-2222-2222-222222222222"
    base = struct(@res, id: id, display_name: "Belt Corp")

    %{
      field: field,
      masked: Map.put(base, field, Masked.new(@vt_token, field)),
      clear: Map.put(base, field, @canary),
      op: %{plane: :operator}
    }
  end

  describe "a plain binary in a vault-routed field of a binding" do
    test "RED: an :mcp seal refuses it; CONTROL: the masked record seals to the mask", ctx do
      assert Chokepoint.seal(:mcp, [], actor: ctx.op, bindings: [{[ctx.clear], @res}]) == {:error, :pii_egress_refused}

      assert {:ok, payload} = Chokepoint.seal(:mcp, [], actor: ctx.op, bindings: [{[ctx.masked], @res}])
      assert mask() in payload.segments
      refute inspect(payload.segments) =~ @canary
    end

    test "RED: it is refused on the tenant plane too (a tenant key's own-org clear read is no exception)", ctx do
      assert Chokepoint.seal(:mcp, [], actor: %{plane: :tenant}, bindings: [{[ctx.clear], @res}]) ==
               {:error, :pii_egress_refused}

      assert {:ok, _} = Chokepoint.seal(:mcp, [], actor: %{plane: :tenant}, bindings: [{[ctx.masked], @res}])
    end

    test "RED: an :embed seal refuses it (a vault-routed resource never embeds, masked or not)", ctx do
      assert Chokepoint.seal(:embed, [], actor: ctx.op, bindings: [{[ctx.clear], @res}]) == {:error, :pii_egress_refused}
      assert Chokepoint.seal(:embed, [], actor: ctx.op, bindings: [{[ctx.masked], @res}]) == {:error, :pii_egress_refused}
    end

    test "RED: only %Masked{}, %Ash.ForbiddenField{} and nil pass an :mcp seal; every other shape in a vault-routed field is refused", ctx do
      refused = [
        {"binary", "plain"},
        {"atom", :plain},
        {"charlist", ~c"plain"},
        {"integer", 42},
        {"float", 4.2},
        {"map", %{"value" => "plain"}},
        {"list", ["plain"]},
        {"look-alike of a masked value", Map.from_struct(Masked.new(@vt_token, ctx.field))},
        {"not loaded", %Ash.NotLoaded{field: ctx.field, type: :attribute}}
      ]

      for {shape, value} <- refused do
        record = Map.put(ctx.masked, ctx.field, value)

        assert Chokepoint.seal(:mcp, [], actor: ctx.op, bindings: [{[record], @res}]) == {:error, :pii_egress_refused},
               "a #{shape} in a vault-routed field passed the belt"
      end

      # CONTROL: the three shapes that do pass
      for value <- [Masked.new(@vt_token, ctx.field), %Ash.ForbiddenField{field: ctx.field, type: :attribute}, nil] do
        record = Map.put(ctx.masked, ctx.field, value)
        assert {:ok, payload} = Chokepoint.seal(:mcp, [], actor: ctx.op, bindings: [{[record], @res}])
        assert payload.segments == [mask()]
      end
    end

    test "CONTROL: a granted :complete still admits the plaintext the grant resolved", ctx do
      grant_on = [grant_egress?: true, grant: Samen.AI.BeltAllowGrant, vault: Samen.AI.BeltVault, repo: :fake_repo]

      assert {:ok, payload} = Chokepoint.seal(:complete, [], [actor: ctx.op, bindings: [{[ctx.masked], @res}]] ++ grant_on)
      assert @granted in payload.segments
    end
  end

  test "the leak detector sees a modeled leak of the canary" do
    assert_leak_detected!("modeled leak: #{@canary}", @canary)
  end
end
