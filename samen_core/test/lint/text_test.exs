defmodule Samen.Lint.TextTest do
  @moduledoc """
  What `mix samen.verify.text` finds in Elixir code (`Samen.Lint.Text`) and how it holds a baseline (`Samen.Lint.Text.Baseline`).
  Templates are read with LiveView's parser, which samen_core does not have: `Samen.Web.TextTemplateTest` in samen_web reads those.
  """
  use ExUnit.Case, async: true

  alias Samen.Lint.Text
  alias Samen.Lint.Text.Baseline

  defp found(source, names \\ []), do: for(finding <- Text.scan_source(source, "lib/a.ex", names), do: {finding.kind, finding.line, finding.text})

  describe "in code, a text is" do
    test "what a flash says, also built from parts" do
      assert found(~S"""
             defmodule A do
               def a(socket, n), do: put_flash(socket, :info, "The contact is archived.")
               def b(socket, n), do: Phoenix.LiveView.put_flash(socket, :error, "Could not save #{n} rows")
               def c(socket, n), do: socket |> put_flash(:info, if(n, do: "All saved", else: "Not saved yet"))
             end
             """) == [
               {:flash, 2, "The contact is archived."},
               {:flash, 3, "Could not save … rows"},
               {:flash, 4, "All saved"},
               {:flash, 4, "Not saved yet"}
             ]
    end

    test "the subject and the bodies of a mail, a message of a validation, and a label" do
      assert found(~S"""
             defmodule A do
               def mail, do: %{subject: "Reset your password", text_body: "Follow the link " <> link(), html_body: "<p>Follow the link</p>"}
               def check, do: {:error, field: :name, message: "is already taken"}
               def table, do: [%{label: "Renewal date", key: "renewal date"}]
               def page(socket), do: assign(socket, :page_title, "Contacts")
               def other(socket), do: assign(socket, page_title: "Companies")
             end
             """) == [
               {:mail, 2, "<p>Follow the link</p>"},
               {:mail, 2, "Follow the link"},
               {:mail, 2, "Reset your password"},
               {:message, 3, "is already taken"},
               {:label, 4, "Renewal date"},
               {:title, 5, "Contacts"},
               {:label, 6, "Companies"}
             ]
    end

    test "the words of a notice, also in the function that words them" do
      assert found(~S"""
             defmodule A do
               def a, do: Engine.notify(%{rendered_body: "Your trial ends soon."})
               def b, do: Engine.notify(%{rendered_body: fn -> "Your trial has ended." end})
               def c, do: Engine.notify(%{rendered_body: fn -> gettext("Your trial ends soon.") end})
             end
             """) == [{:mail, 2, "Your trial ends soon."}, {:mail, 3, "Your trial has ended."}]
    end

    test "what a function or a variable says whose name is that of a text, a single word too" do
      assert found(~S"""
             defmodule A do
               defp status_label(:open), do: "open"
               defp status_label(other) when is_atom(other), do: to_string(other)
               def auth_content(token), do: {"Confirm your address", "Your code is #{token}."}
               def send(to) do
                 subject = "Your invoice is ready"
                 deliver(to, subject)
               end
               defp color(:open), do: "Bright green"
             end
             """) == [
               {:worded, 2, "open"},
               {:worded, 4, "Confirm your address"},
               {:worded, 4, "Your code is …."},
               {:worded, 6, "Your invoice is ready"}
             ]
    end

    test "the default of a component's attribute" do
      assert found(~S"""
             defmodule A do
               attr :label, :string, default: "Save changes"
               attr :kind, :string, default: "primary", doc: "Which of the two looks"
             end
             """) == [{:default, 2, "Save changes"}]
    end
  end

  describe "no text is" do
    test "one that goes through Gettext" do
      assert found(~S"""
             defmodule A do
               def a(socket), do: put_flash(socket, :info, gettext("The contact is archived."))
               def b(n), do: %{subject: ngettext("One reply", "%{count} replies", n), message: Gettext.gettext(X, "is already taken")}
               def c_label, do: pgettext("state", "Open")
               @plans [%{label: gettext_noop("Trial plan")}]
             end
             """) == []
    end

    test "what a developer reads, a path, a query, a list of classes or a format of a date" do
      assert found(~S'''
             defmodule A do
               @moduledoc "Reads the contacts of one organization."
               @doc label: "Some words here"
               def a, do: raise(ArgumentError, message: "The option is missing")
               def b_label, do: Logger.info("The job is done")
               def c_label(d), do: Calendar.strftime(d, "%A at %H")
               def d_text, do: "SELECT id FROM people"
               def e_label(x), do: if(x == "Not a label", do: "row-open is-active")
               def f, do: %{label: "contacts/index", title: "Samen.Web.Page", message: "https://example.com/a b"}
             end
             ''') == []
    end

    test "a line with a reason, its own or the one below it; without a reason the line counts" do
      assert found(~S"""
             defmodule A do
               def a, do: %{label: "Renewal date"} # text: only operators at a shell see it
               # text: a header of a file other programs read
               def b, do: %{label: "Renewal date"}
               def c, do: %{label: "Counted here"}
               # text:
               def d, do: %{label: "Counted too"}
             end
             """) == [{:label, 5, "Counted here"}, {:label, 7, "Counted too"}]
    end

    test "a name the app listed; with a word beside it the text counts" do
      source = ~S'%{label: "Acme Freight", title: "Acme Freight settings"}'
      assert found(source, ["Acme Freight"]) == [{:label, 1, "Acme Freight settings"}]
      assert length(found(source)) == 2
    end
  end

  test "a gettext call that runs when the module compiles is found, and no reason excuses it" do
    assert found(~S"""
           defmodule A do
             # text: a reason does not help
             @plans [%{label: gettext("Trial")}]
             attr :label, :string, default: ngettext("One", "%{count}", 1)
             @kinds [gettext_noop("Trial")]
             @gettext [:gettext]
             def a, do: gettext("Trial")
           end
           """) == [{:compile_time, 3, "gettext(…)"}, {:compile_time, 4, "ngettext(…)"}]
  end

  test "a file with a reason for the whole file has none, but a call that runs at compile time is still found" do
    source = """
    defmodule A do
      # text of this file: a format that another program reads
      def label, do: "First line"
      attr :title, :string, default: gettext("Save")
    end
    """

    assert [{:compile_time, 4, _}] = found(source)
    # CONTROL: without the reason the text counts, and a reason needs words
    assert {:worded, 3, "First line"} in found(String.replace(source, "text of this file: a", "a"))
    assert {:worded, 3, "First line"} in found(String.replace(source, ~r/file: .*/, "file: "))
  end

  describe "with `every: true`, a text is" do
    defp every(source), do: for(finding <- Text.scan_source(source, "lib/a.ex", [], every: true), do: {finding.kind, finding.line, finding.text})

    test "every string that looks like words, under whatever name, with its reason on its own line" do
      source = ~S"""
      defmodule A do
        def why(:gone, n), do: "The page is gone since #{n} days"
        def pair(all \\ "All of them"), do: {"Any member", all}
        # text: the program reads this
        def key, do: "Any admin"
      end
      """

      assert every(source) == [{:string, 2, "The page is gone since … days"}, {:string, 3, "All of them"}, {:string, 3, "Any member"}]
      assert found(source) == []
    end

    test "but not what a developer reads, a pattern, a comparison, a code or markup without words" do
      assert every(~S"""
             defmodule A do
               @moduledoc "Says things"
               @type t :: %{required(String.t()) => integer()}
               def a("Any member"), do: raise(ArgumentError, "This is wrong")
               def b(x), do: if(x == "Any member", do: "GET", else: "USD")
               def c(x), do: case(x, do: ("Any member" -> ~s(<svg viewBox="0 0 1 1"><path d="M0 0"/></svg>)))
               def d, do: ~w(Any member)
             end
             """) == []
    end
  end

  describe "words?/1" do
    test "takes a capitalised word and two words, in any alphabet" do
      for text <- ["Save", "Save!", "in progress", "Één keer", "Überfällig", "Сохранить", "3 days left"], do: assert(Text.words?(text), text)
    end

    test "leaves a key, an address, a class list and a module" do
      for text <- ["save", "in_progress", "https://example.com/a b", "btn-primary is-open", "Elixir.Samen", "a:b:c", "", "42", "color: red;"], do: refute(Text.words?(text), text)
    end
  end

  describe "the baseline" do
    @scan [{"lib/a.ex", [%{kind: :flash, line: 3, text: "All saved"}, %{kind: :label, line: 9, text: "Renewal date"}]}]

    test "passes the same count" do
      assert Baseline.check(@scan, %{"lib/a.ex" => 2}) == []
      assert Baseline.check([], %{}) == []
    end

    test "a file with more, or one that is not listed, fails with each text and its line" do
      for baseline <- [%{"lib/a.ex" => 1}, %{}] do
        assert [violation] = Baseline.check(@scan, baseline)
        assert violation =~ "lib/a.ex: 2 text(s) outside Gettext, #{baseline["lib/a.ex"] || 0} allowed"
        assert violation =~ ~s(lib/a.ex:3 flash "All saved")
        assert violation =~ ~s(lib/a.ex:9 label "Renewal date")
      end
    end

    test "a file with fewer fails until the count is lowered, and so does a listed file without texts" do
      assert [violation] = Baseline.check(@scan, %{"lib/a.ex" => 3})
      assert violation =~ "the baseline says 3. Lower it"
      assert [violation] = Baseline.check([], %{"lib/gone.ex" => 1})
      assert violation =~ "lib/gone.ex: 0 text(s)"
    end

    test "a call that runs at compile time is wrong whatever the count says, and is not counted" do
      scan = [{"lib/a.ex", [%{kind: :compile_time, line: 3, text: "gettext(…)"}]}]
      assert [violation] = Baseline.check(scan, %{})
      assert violation =~ "lib/a.ex:3: gettext(…) runs when the module compiles"
      assert Baseline.check(scan, %{"lib/a.ex" => 1}) |> length() == 2
    end

    test "is written, read back, and never raised" do
      root = Path.join(System.tmp_dir!(), "samen_text_baseline_#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)

      assert Baseline.read(root) == {:ok, %{}}
      assert Baseline.write(root, @scan) == {:ok, 2}
      assert Baseline.read(root) == {:ok, %{"lib/a.ex" => 2}}

      # The same total in another file is a text that moved.
      assert Baseline.write(root, [{"lib/b.ex", elem(hd(@scan), 1)}]) == {:ok, 2}
      assert Baseline.read(root) == {:ok, %{"lib/b.ex" => 2}}

      assert {:error, why} = Baseline.write(root, @scan ++ [{"lib/b.ex", [%{kind: :label, line: 1, text: "One more"}]}])
      assert why =~ "there are 3 texts outside Gettext and the baseline has 2"
      assert Baseline.read(root) == {:ok, %{"lib/b.ex" => 2}}

      assert Baseline.write(root, []) == {:ok, 0}
      assert {:error, _} = Baseline.write(root, @scan)
    end

    test "that contradicts itself is an error, not an empty one" do
      assert Baseline.parse("# head\nlib/a.ex\t2\ntotal\t2\n") == {:ok, %{"lib/a.ex" => 2}}

      for broken <- ["lib/a.ex\t2\ntotal\t3\n", "lib/a.ex\t2\n", "", "lib/a.ex\ttwo\ntotal\t2\n", "lib/a.ex 2\ntotal\t2\n", "lib/a.ex\t1\nlib/a.ex\t1\ntotal\t2\n", "total\t0\ntotal\t0\n"] do
        assert {:error, why} = Baseline.parse(broken), inspect(broken)
        assert why =~ "priv/text_baseline.tsv is not what"
      end
    end
  end

  describe "in this repository" do
    @apps ~w(samen_core samen_web demo driftwood pawchart)

    defp repo, do: Samen.Lint.KernelSwallow.repo_root()

    test "the check runs for each app, as a whole command" do
      steps = File.read!(Path.join(repo(), "ci/steps.conf"))
      for {app, args} <- [{"samen_core", ""}, {"samen_web", " --every"}], do: assert(steps =~ ~r/^(cmd = |    )mix samen\.verify\.text#{args}\ncwd = #{app}$/m, app)
      for app <- ["demo", "driftwood", "pawchart"], do: assert(File.read!(Path.join([repo(), app, "ci.sh"])) =~ ~r/^mix samen\.verify\.text$/m, app)
    end

    test "no baseline has more texts than the merge base has" do
      with {base, 0} <- System.cmd("git", ["merge-base", "HEAD", "origin/main"], cd: repo(), stderr_to_stdout: true) do
        for app <- @apps do
          {:ok, now} = Baseline.read(Path.join(repo(), app))

          case System.cmd("git", ["show", "#{String.trim(base)}:#{app}/#{Baseline.file_name()}"], cd: repo(), stderr_to_stdout: true) do
            {text, 0} ->
              {:ok, then} = Baseline.parse(text)
              assert total(now) <= total(then), "#{app} has #{total(now)} texts outside Gettext and the merge base has #{total(then)}: a baseline only goes down"

            # The commit that brings the check brings the file.
            _ ->
              assert map_size(now) > 0, app
          end
        end
      else
        # A shallow checkout must not switch the comparison off in CI.
        _ -> if System.get_env("CI") not in [nil, ""], do: flunk("no merge base with origin/main in CI (fetch-depth: 0)")
      end
    end

    defp total(counts), do: counts |> Map.values() |> Enum.sum()
  end
end
