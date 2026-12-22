defmodule DoubleEntryLedger.LoadTesting.Report do
  @moduledoc """
  Reports a load task's result: one Markdown table row, and a failure when a
  check did not hold.

  When `LOAD_REPORT` names a file, `finish/2` appends the run's row to it,
  writing the table header first when the file is new; CI copies the file to
  the run's summary page. Without it nothing is written. Either way the task
  then fails with `Mix.raise/1` if any check failed, so a failed run still
  has its row.

  Throughput, latency and retries are reported, not checked.
  """

  alias DoubleEntryLedger.CommandQueue.Config

  @type result :: %{
          task: String.t(),
          description: String.t(),
          batching: String.t(),
          commands: non_neg_integer(),
          seconds: float(),
          summary: map(),
          failures: [String.t()]
        }

  @doc "Appends the run's row to `path` (if given), then raises on failed checks."
  @spec finish(result(), String.t() | nil) :: :ok
  def finish(result, path \\ System.get_env("LOAD_REPORT")) do
    write(path, result)

    case result.failures do
      [] -> :ok
      failures -> Mix.raise("#{result.task} failed: #{Enum.join(failures, "; ")}")
    end
  end

  @doc "A title, what the table shows, and its column names."
  @spec header() :: String.t()
  def header do
    """
    ### Load test results

    One row per load task. Commands, Seconds and Per second cover only the \
    timed phase; setup and pre-fill are not timed. Latency is per command, \
    from its processing span. A run passes when no call failed, every drained \
    command ended up processed, and the books balance; retries and speed are \
    shown, not checked.

    | Task | What it runs | Batching | Commands | Seconds | Per second | \
    Latency p50 / p95 / p99 (ms) | Retries | Dead letters | Result |
    |---|---|---|---:|---:|---:|---:|---:|---:|---|
    """
  end

  @doc "One table row for the run."
  @spec row(result()) :: String.t()
  def row(%{summary: summary} = result) do
    cells = [
      result.task,
      result.description,
      result.batching,
      Integer.to_string(result.commands),
      decimals(result.seconds, 2),
      decimals(rate(result.commands, result.seconds), 1),
      Enum.map_join([summary.p50, summary.p95, summary.p99], " / ", &decimals(&1 / 1000, 1)),
      Integer.to_string(summary.retries + summary.occ_retries),
      Integer.to_string(summary.dead_letters),
      outcome(result.failures)
    ]

    "| " <> Enum.join(cells, " | ") <> " |\n"
  end

  @doc "How the queue processes commands: `off` or `on (size N)`."
  @spec batching() :: String.t()
  def batching do
    if Config.batch_enabled?(), do: "on (size #{Config.batch_size()})", else: "off"
  end

  @doc "The failed check for a run that completed no command."
  @spec nothing_ran(non_neg_integer()) :: [String.t()]
  def nothing_ran(0), do: ["no commands completed"]
  def nothing_ran(_completed), do: []

  defp write(nil, _result), do: :ok

  defp write(path, result) do
    if not File.exists?(path), do: File.write!(path, header())
    File.write!(path, row(result), [:append])
  end

  defp rate(_commands, seconds) when seconds == 0, do: 0.0
  defp rate(commands, seconds), do: commands / seconds

  defp outcome([]), do: "pass"
  defp outcome(failures), do: "FAIL: " <> Enum.join(failures, "; ")

  defp decimals(number, places), do: :erlang.float_to_binary(number * 1.0, decimals: places)
end
