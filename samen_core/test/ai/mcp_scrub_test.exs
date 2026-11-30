defmodule Samen.AI.Mcp.ScrubTest do
  @moduledoc """
  A generated tool masks a value that carries a vault token, and only that: the vault's own grammar decides
  (`"vt_"` plus 32 lowercase hex), so an event id such as `evt_123` is served and a map key that merely contains
  `vt_` does not hide its page. A real token is masked in a string, a list, a map value and a map key, and the final
  scrub still refuses one.
  """
  use ExUnit.Case, async: true

  alias Samen.AI.Mcp.Scrub

  @mask Samen.Masked.mask()
  @token "vt_0123456789abcdef0123456789abcdef"

  describe "clear/1" do
    test "RED: a value that only contains vt_ is served as it is; CONTROL: a real token in the same shapes is masked" do
      assert Scrub.clear("evt_123") == {"evt_123", 0}
      assert Scrub.clear("vt_short") == {"vt_short", 0}
      assert Scrub.clear(["evt_1", "x"]) == {["evt_1", "x"], 0}
      assert Scrub.clear(%{"note" => "evt_9"}) == {%{"note" => "evt_9"}, 0}

      assert Scrub.clear(@token) == {@mask, 1}
      assert Scrub.clear("keep #{@token} safe") == {@mask, 1}
      assert Scrub.clear(["ok", @token]) == {["ok", @mask], 1}
      assert Scrub.clear(%{"a" => @token, "b" => "fine"}) == {%{"a" => @mask, "b" => "fine"}, 1}
    end

    test "RED: a map key that only contains vt_ does not block its map; CONTROL: a key that is a token masks the whole map" do
      assert Scrub.clear(%{"evt_key" => 1, "other" => 2}) == {%{"evt_key" => 1, "other" => 2}, 0}
      assert Scrub.clear(%{@token => 1, "other" => 2}) == {@mask, 1}
      assert Scrub.clear(%{"nested" => %{"x_#{@token}" => 1}}) == {%{"nested" => @mask}, 1}
    end
  end

  describe "belt/1" do
    test "RED: the final scrub accepts a value that only contains vt_; CONTROL: it still refuses a real token" do
      payload = %{"data" => [%{"id" => "1", "note" => "evt_123", "evt_key" => ["vt_short"]}]}
      assert {:ok, _} = Samen.AI.Chokepoint.seal(:mcp, [], meta: %{payload: Scrub.belt(payload)})

      leaked = %{"data" => [%{"id" => "1", "note" => "x #{@token} y"}]}
      assert {:error, :pii_egress_refused} = Samen.AI.Chokepoint.seal(:mcp, [], meta: %{payload: Scrub.belt(leaked)})

      keyed = %{"data" => [%{@token => 1}]}
      assert {:error, :pii_egress_refused} = Samen.AI.Chokepoint.seal(:mcp, [], meta: %{payload: Scrub.belt(keyed)})

      # the control that makes the first assertion mean something: the scrub without the view refuses the same payload
      assert {:error, :pii_egress_refused} = Samen.AI.Chokepoint.seal(:mcp, [], meta: %{payload: payload})
    end
  end
end
