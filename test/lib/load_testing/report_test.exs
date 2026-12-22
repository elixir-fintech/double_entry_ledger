Code.require_file("test/performance/report.ex")

defmodule DoubleEntryLedger.LoadTesting.ReportTest do
  @moduledoc """
  The load tasks' result rows and checks (`test/performance/report.ex`). The
  test build does not compile `test/performance/`, so the module is loaded
  here.
  """
  use ExUnit.Case, async: true

  alias DoubleEntryLedger.LoadTesting.Report

  @summary %{p50: 2100, p95: 4000, p99: 5200, retries: 1, occ_retries: 2, dead_letters: 0}

  @passing %{
    task: "load.drain",
    description:
      "200 creates enqueued through `CommandApi`, then drained by one leased processor",
    batching: "on (size 50)",
    commands: 200,
    seconds: 0.7,
    summary: @summary,
    failures: []
  }

  setup do
    path = Path.join(System.tmp_dir!(), "load_report_#{System.unique_integer([:positive])}.md")
    on_exit(fn -> File.rm(path) end)
    %{path: path}
  end

  test "a passing run's row" do
    assert Report.row(@passing) ==
             "| load.drain | 200 creates enqueued through `CommandApi`, then drained by one " <>
               "leased processor | on (size 50) | 200 | 0.70 | 285.7 | 2.1 / 4.0 / 5.2 | 3 | 0 | pass |\n"
  end

  test "a failing run's row lists every failed check" do
    failing = %{@passing | failures: ["2 dead_letter", "books unbalanced"]}

    assert String.ends_with?(
             Report.row(failing),
             "| FAIL: 2 dead_letter; books unbalanced |\n"
           )
  end

  test "a run with no commands has a rate of zero" do
    assert Report.row(%{@passing | commands: 0, seconds: 0.0}) ==
             "| load.drain | 200 creates enqueued through `CommandApi`, then drained by one " <>
               "leased processor | on (size 50) | 0 | 0.00 | 0.0 | 2.1 / 4.0 / 5.2 | 3 | 0 | pass |\n"
  end

  test "no completed commands is a failed check" do
    assert Report.nothing_ran(0) == ["no commands completed"]
  end

  test "completed commands are no failed check" do
    assert Report.nothing_ran(5) == []
  end

  test "without a report path nothing is written", %{path: path} do
    assert Report.finish(@passing, nil) == :ok
    refute File.exists?(path)
  end

  test "runs reported to one file share its header", %{path: path} do
    second = %{@passing | task: "load.mixed_drain"}

    assert Report.finish(@passing, path) == :ok
    assert Report.finish(second, path) == :ok

    assert File.read!(path) == Report.header() <> Report.row(@passing) <> Report.row(second)
  end

  test "the header explains the table before its column names" do
    assert Report.header() =~
             ~r/\A### Load test results\n\nOne row per load task\..*\n\n\| Task \| What it runs \| Batching \|/s
  end

  test "a failed run is reported before the task fails", %{path: path} do
    failing = %{@passing | failures: ["books unbalanced"]}

    assert_raise Mix.Error, ~r/books unbalanced/, fn -> Report.finish(failing, path) end

    assert File.read!(path) == Report.header() <> Report.row(failing)
  end
end
