defmodule DoubleEntryLedger.Features.Support.CommandQueue do
  @moduledoc """
  Starts the processes an `InstanceProcessor` needs for every scenario.

  `start_command_queue: false` in the test config keeps
  `CommandQueue.Supervisor` down, so nothing discovers enqueued work on
  its own: a step starts the processor itself (see
  `AsyncCommandProcessingSteps`). The processor registers under
  `CommandQueue.Registry` and runs its worker tasks under
  `CommandQueue.WorkerSupervisor`, which the queue supervisor would
  otherwise own; both are started here under the test supervisor, the
  way `InstanceProcessorTest` does it. They are globally named, so an
  `@async` feature would need its own arrangement.

  A scenario about the queue supervisor itself replaces the two with the
  real tree through `start_supervisor!/0`, and drives and observes it
  with the other functions here.
  """

  use Cucumber.Hooks
  import ExUnit.Assertions, only: [flunk: 1]

  alias DoubleEntryLedger.CommandQueue
  alias DoubleEntryLedger.CommandQueue.InstanceMonitor

  @claim_event [:double_entry_ledger, :command, :claim]
  @renewed_event [:double_entry_ledger, :lease, :renewed]

  # Shorter than the 20 second lease, so a pause nobody ends does not cost
  # the processor its ledger.
  @max_pause 10_000

  @doc """
  Starts `CommandQueue.Supervisor`. It owns the registry and the worker
  supervisor under the names the hook gave its own, so those stop first.
  """
  @spec start_supervisor!() :: pid()
  def start_supervisor! do
    :ok = ExUnit.Callbacks.stop_supervised!(CommandQueue.WorkerSupervisor)
    :ok = ExUnit.Callbacks.stop_supervised!(CommandQueue.Registry)
    ExUnit.Callbacks.start_supervised!(CommandQueue.Supervisor)
  end

  @doc """
  Returns once the monitor has dealt with everything the caller sent it
  before: no acquisition is running, every lease acquired has a processor
  or was given back, and the lease events are in the caller's mailbox.
  """
  @spec settle_monitor() :: :ok
  def settle_monitor do
    :sys.get_state(InstanceMonitor)

    wait_until("no acquisition is running", fn ->
      Task.Supervisor.children(CommandQueue.AcquireSupervisor) == []
    end)

    # The monitor answers a task before it emits the task's lease events.
    :sys.get_state(InstanceMonitor)
    :ok
  end

  @doc """
  Waits until every processor has exited, which is after it released its
  lease and is what frees its slot.
  """
  @spec await_processors_exited() :: :ok
  def await_processors_exited do
    wait_until("every processor has exited", fn ->
      DynamicSupervisor.count_children(CommandQueue.InstanceSupervisor).active == 0
    end)
  end

  @doc """
  Blocks every processor right after it claims, holding its lease but not
  the shared connection: the claim event follows the claim's transaction.
  The scenario process gets `{:claim_paused, ref, pid, instance_id}` for
  each, with the returned `ref`. Ends with `resume_claims/2`, with the
  scenario process, or after #{@max_pause} ms.
  """
  @spec pause_claims() :: reference()
  def pause_claims, do: pause_at(@claim_event, :claim_paused)

  @doc """
  Blocks a processor right after it renewed its lease, before it starts its
  next command. As `pause_claims/0`, with the message
  `{:renewal_paused, ref, pid, instance_id}`.
  """
  @spec pause_renewals() :: reference()
  def pause_renewals, do: pause_at(@renewed_event, :renewal_paused)

  @doc "Lets the paused `pids` go on. Later claims are not paused."
  @spec resume_claims(reference(), [pid()]) :: :ok
  def resume_claims(ref, pids) do
    :ok = :telemetry.detach(handler_id(ref))
    Enum.each(pids, &send(&1, {:resume_claim, ref}))
  end

  # Runs in the worker task, or for a batch in the processor itself. Without
  # the `:DOWN` a failed scenario would wait for the pause to run out, since a
  # processor blocked here cannot react to its supervisor's shutdown.
  @doc false
  def pause(_event, _measurements, metadata, %{scenario: scenario, ref: ref, message: message}) do
    monitor = Process.monitor(scenario)
    send(scenario, {message, ref, self(), metadata.instance_id})

    receive do
      {:resume_claim, ^ref} -> :ok
      {:DOWN, ^monitor, :process, ^scenario, _reason} -> :ok
    after
      @max_pause -> :ok
    end

    Process.demonitor(monitor, [:flush])
  end

  defp pause_at(event, message) do
    ref = make_ref()
    config = %{scenario: self(), ref: ref, message: message}

    :ok = :telemetry.attach(handler_id(ref), event, &__MODULE__.pause/4, config)
    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler_id(ref)) end)
    ref
  end

  defp handler_id(ref), do: "cucumber-pause-#{inspect(ref)}"

  # About five seconds in total. Public for `Support.Processor`.
  @doc false
  def wait_until(what, fun, attempts \\ 250)
  def wait_until(what, _fun, 0), do: flunk("timed out waiting until #{what}")

  def wait_until(what, fun, attempts) do
    if fun.() do
      :ok
    else
      Process.sleep(20)
      wait_until(what, fun, attempts - 1)
    end
  end

  before_scenario context do
    ExUnit.Callbacks.start_supervised!(
      {Registry, keys: :unique, name: DoubleEntryLedger.CommandQueue.Registry}
    )

    ExUnit.Callbacks.start_supervised!(
      {Task.Supervisor, name: DoubleEntryLedger.CommandQueue.WorkerSupervisor}
    )

    {:ok, context}
  end
end
