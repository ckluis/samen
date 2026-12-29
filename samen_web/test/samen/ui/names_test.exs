defmodule Samen.UI.NamesTest do
  @moduledoc """
  The names of statuses, roles and fields, and the messages of a form, in the language of the page (`Samen.UI.Names`, `Samen.UI.Errors`).
  """
  use ExUnit.Case, async: true

  alias Samen.UI.{Errors, Names}

  defp in_brackets(fun), do: Gettext.with_locale(Samen.Web.Gettext, "en_XA", fun)

  test "a value is shown as it is stored, as a label, or within a sentence" do
    assert Names.name(:in_progress) == "in_progress"
    assert Names.name("in_progress") == "in_progress"
    assert Names.words(:in_progress) == "In progress"
    assert Names.lower(:in_progress) == "in progress"
  end

  test "in another language it is the translation, and a value no translation knows stays as it is" do
    assert in_brackets(fn -> {Names.name(:past_due), Names.words("past_due"), Names.lower(:past_due)} end) == {"[past_due]", "[past_due]", "[past_due]"}
    assert Gettext.with_locale(Samen.Web.Gettext, "de", fn -> Names.words(:own_stage) end) == "Own stage"
  end

  test "nothing, a number and a masked value pass" do
    masked = %Samen.Masked{token: "vt_x", label: :v}
    for value <- [nil, "", 3, masked], show <- [&Names.name/1, &Names.words/1, &Names.lower/1], do: assert(show.(value) == value)
  end

  # Every value of every closed list of the framework's resources has a place in the translations, and so has every field a card or a form names.
  @shown ~r/\.(Crm|Billing|Support|Work|Calendar|Marketing|Docs|Mailbox|Chat|Files|Outreach)\.|Primitives\.(File|Notification)$|Identity\.(Org|User|Membership|Invitation)$/
  @apps_own ~r/^x_/
  @unnamed ~r/^x_|_id$|^id$|_ref$|digest|secret|^custom$|^(inserted|updated)_at$/

  test "the list holds every value and every named field of the framework's resources, and every reason a run fails for" do
    resources = for domain <- Application.fetch_env!(:samen_web, :ash_domains), resource <- Ash.Domain.Info.resources(domain), uniq: true, do: resource
    framework = Enum.reject(resources, &(inspect(&1) =~ "WebTest.Records."))

    values =
      for resource <- framework, attribute <- Ash.Resource.Info.attributes(resource), not (to_string(attribute.name) =~ @apps_own),
          value <- List.wrap((attribute.constraints || [])[:one_of]), uniq: true, do: to_string(value)

    fields =
      for resource <- framework, inspect(resource) =~ @shown, attribute <- Ash.Resource.Info.public_attributes(resource), name = to_string(attribute.name),
          not (name =~ @unnamed), uniq: true, do: name

    # CONTROL: the lists that are read are not empty
    assert length(values) > 200 and length(fields) > 100
    assert (values ++ fields ++ Enum.map(Samen.Automation.ErrorKind.all(), &to_string/1)) |> Enum.uniq() |> Enum.reject(&(&1 in Names.all())) == []
  end

  describe "a message of a form" do
    test "has its values, in English as Ash words it" do
      assert Errors.text({"must be greater than %{greater_than}", greater_than: 0}) == "must be greater than 0"
      assert Errors.text({"is required", []}) == "is required"
    end

    test "is translated before its values stand in it" do
      assert in_brackets(fn -> Errors.text({"must be greater than %{greater_than}", greater_than: 0}) end) == "[must be greater than 0]"
      assert in_brackets(fn -> Errors.text("is required") end) == "[is required]"
    end

    test "of the app's own stays as it is where no translation knows it" do
      assert Gettext.with_locale(Samen.Web.Gettext, "de", fn -> Errors.text({"needs %{n} seats", n: 3}) end) == "needs 3 seats"
    end

    test "never shows an unknown term" do
      assert Errors.text(%{typed: "canary"}) == "is invalid"
      assert Errors.text(nil) == "is invalid"
    end

    test "the messages of Ash's own types and validations are in the list" do
      dir = Path.join(Mix.Project.deps_paths()[:ash], "lib/ash")
      sources = for path <- Path.wildcard(dir <> "/type/{integer,float,decimal,string,ci_string,enum}.ex") ++ Path.wildcard(dir <> "/resource/validation/{compare,string_length,present,one_of}.ex"), do: File.read!(path)
      said = for source <- sources, [_, text] <- Regex.scan(~r/(?:error_message\(|message: |error, )"((?:must|length|expected|is) [^"#]+)"/, source), uniq: true, do: text

      assert length(said) > 10
      assert Enum.reject(said, &(&1 in Errors.all())) == []
    end
  end
end
