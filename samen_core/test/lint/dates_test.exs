defmodule Samen.Lint.DatesTest do
  @moduledoc "What `mix samen.verify.dates` finds in a page or a mail, what passes, and the baseline it is held to."
  use ExUnit.Case, async: true

  alias Samen.Lint.Dates
  alias Samen.Lint.Text.Baseline

  defp found(source, path \\ "lib/app_web/page.ex"), do: for(finding <- Dates.scan_source(source, path), do: {finding.line, finding.kind, finding.text})

  test "a date a page formats itself is found, in a pipe and as a captured function too" do
    assert found("""
           defmodule Page do
             def a(at), do: Calendar.strftime(at, "%Y")
             def b(at), do: at |> DateTime.to_date() |> Date.to_iso8601()
             def c(ats), do: Enum.map(ats, &NaiveDateTime.to_string/1)
             def d, do: Date.utc_today()
             def e(day), do: "\#{day.year}-\#{day.month}"
           end
           """) == [
             {2, :format, "Calendar.strftime"},
             {3, :format, "Date.to_iso8601"},
             {3, :day, "DateTime.to_date"},
             {4, :format, "NaiveDateTime.to_string"},
             {5, :today, "Date.utc_today"},
             {6, :format, "a text of .year and .month"}
           ]
  end

  test "Samen.Format passes, and so do a doc, a comment and arithmetic with a year" do
    assert found("""
           defmodule Page do
             @moduledoc "Not `Date.utc_today()`, nor Calendar.strftime(at, x)."
             # Date.utc_today()
             def a(at), do: Samen.Format.datetime(at)
             def b(day), do: "\#{day.year}"
             def c(a, b), do: a.year * 12 + b.month
             def d, do: Samen.TimeZones.today()
           end
           """) == []
  end

  test "in a template the line is the file's, and an attribute that a program reads passes" do
    source = ~S'''
    defmodule Page do
      def page(assigns) do
        ~H"""
        <time datetime={DateTime.to_iso8601(@at)}>{Samen.Format.datetime(@at)}</time>
        <td id={"cell-#{Date.to_iso8601(@day)}"}>{Date.to_iso8601(@day)}</td>
        <i title={Date.to_iso8601(@day)} data-at={Calendar.strftime(@at, "%H")}></i>
        """
      end
    end
    '''

    assert found(source) == [{5, :format, "Date.to_iso8601"}, {6, :format, "Calendar.strftime"}, {6, :format, "Date.to_iso8601"}]
    assert [{1, :today, "Date.utc_today"}] = found("<p>{Date.utc_today()}</p>\n", "lib/app_web/page.html.heex")
  end

  test "a reason excuses its line and the next, and an empty one does not" do
    line = "  def a(at), do: DateTime.to_iso8601(at)"
    assert found("defmodule A do\n  # date: the export is in UTC\n#{line}\nend") == []
    assert found("defmodule A do\n#{line} # date: the export is in UTC\nend") == []
    assert [_] = found("defmodule A do\n  # date:\n#{line}\nend")
    assert [{4, _, _}] = found("defmodule A do\n  # date: the export is in UTC\n\n#{line}\nend")
  end

  @tag :tmp_dir
  test "it reads the files people see: a web layer, a template, a mail; and no other", %{tmp_dir: root} do
    write = fn path, source ->
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), source)
    end

    today = "defmodule A do\n  def a, do: Date.utc_today()\nend\n"
    for path <- ["lib/app_web/a.ex", "lib/app_web.ex", "lib/samen/web/a.ex", "lib/samen/ui/a.ex", "lib/app/job.ex", "lib/mix/tasks/web/a.ex"], do: write.(path, today)
    write.("lib/app/mail.ex", "defmodule M do\n  def m, do: %{text_body: \"\#{Date.utc_today()}\"}\nend\n")

    assert for({path, [_]} <- Dates.scan(root), do: path) == ~w(lib/app/mail.ex lib/app_web.ex lib/app_web/a.ex lib/samen/ui/a.ex lib/samen/web/a.ex)

    # the baseline: a file of its own, whose counts only go down
    assert {:ok, 5} = Baseline.write(root, Dates.scan(root), :dates)
    assert {:ok, baseline} = Baseline.read(root, :dates)
    assert Baseline.check(Dates.scan(root), baseline, :dates) == []
    refute File.exists?(Path.join(root, "priv/text_baseline.tsv"))

    write.("lib/app_web/b.ex", today)
    assert [more] = Baseline.check(Dates.scan(root), baseline, :dates)
    assert more =~ "lib/app_web/b.ex: 1 date(s) written by hand, 0 allowed. Write Samen.Format.date(…)"
    assert more =~ "lib/app_web/b.ex:2 today \"Date.utc_today\""
    assert {:error, why} = Baseline.write(root, Dates.scan(root), :dates)
    assert why =~ "there are 6 date(s) written by hand and the baseline has 5"

    for path <- ["lib/app_web/b.ex", "lib/app_web/a.ex"], do: write.(path, "defmodule A do\nend\n")
    assert [fewer] = Baseline.check(Dates.scan(root), baseline, :dates)
    assert fewer =~ "Lower it: mix samen.verify.dates --write-baseline"
    assert {:ok, 4} = Baseline.write(root, Dates.scan(root), :dates)
  end
end
