defmodule DoubleEntryLedger.Features.Support.Processor do
  @moduledoc """
  Runs one real `InstanceProcessor` that a step can hold halfway through its
  queue. `CommandQueue.pause_claims/0` holds it at a claim; the functions
  here hold it elsewhere.

  A processor stopped in the middle of a query takes the scenario's database
  connection with it. So the test supervisor owns the processor, not the
  scenario process, and a guard started after it, and therefore stopped
  before it, lets the processor work off its queue when the scenario ends,
  whether it passed or failed.
  """

  import ExUnit.Assertions, only: [assert_receive: 2, flunk: 1]

  alias DoubleEntryLedger.CommandQueue.{InstanceProcessor, Lease}
  alias DoubleEntryLedger.Features.Support.CommandQueue

  defmodule Guard do
    @moduledoc false
    use GenServer, restart: :temporary, shutdown: 20_000

    require Logger

    def start_link(processor), do: GenServer.start_link(__MODULE__, processor)

    @impl true
    def init(processor) do
      Process.flag(:trap_exit, true)
      {:ok, processor}
    end

    # The scenario process is gone by now, which ended any pause.
    @impl true
    def terminate(_reason, processor) do
      monitor = Process.monitor(processor)
      resume(processor)

      receive do
        {:DOWN, ^monitor, :process, ^processor, _reason} -> :ok
      after
        10_000 -> Logger.error("the scenario's processor is still running; stopping it")
      end
    end

    # Harmless when it is not suspended, and exits when it is already gone.
    defp resume(processor) do
      :sys.resume(processor)
    catch
      :exit, _reason -> :ok
    end
  end

  @doc """
  Starts a processor holding `grant`. Returns its pid and the reference of
  the caller's monitor on it.
  """
  @spec start!(Lease.Grant.t()) :: {pid(), reference()}
  def start!(grant) do
    processor =
      ExUnit.Callbacks.start_supervised!(
        {InstanceProcessor, instance_id: grant.instance_id, grant: grant}
      )

    ExUnit.Callbacks.start_supervised!({Guard, processor})
    {processor, Process.monitor(processor)}
  end

  @doc """
  Lets the paused `worker` finish its command while `processor` is suspended.
  The processor then has the result in its mailbox and nothing in flight, and
  starts no other command until `run_renewal/1`.
  """
  @spec suspend_after_command(pid(), pid(), reference()) :: :ok
  def suspend_after_command(processor, worker, claim_pause) do
    monitor = Process.monitor(worker)
    :ok = :sys.suspend(processor)
    :ok = CommandQueue.resume_claims(claim_pause, [worker])
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 5_000
    :ok
  end

  @doc """
  Sends the suspended `processor` what its renewal timer sends and resumes
  it. The message is behind the finished command's result and ahead of the
  next command. Returns when the processor has renewed, and is paused there,
  or has stopped.
  """
  @spec run_renewal(pid()) :: :ok
  def run_renewal(processor) do
    pause = CommandQueue.pause_renewals()
    monitor = Process.monitor(processor)
    send(processor, :renew_lease)
    :ok = :sys.resume(processor)

    receive do
      {:renewal_paused, ^pause, ^processor, _instance_id} -> :ok
      {:DOWN, ^monitor, :process, ^processor, _reason} -> :ok
    after
      5_000 -> flunk("the processor neither renewed its lease nor stopped")
    end

    Process.demonitor(monitor, [:flush])
    :ok
  end

  @doc """
  Returns once `processor` found the lease row locked while handing its claim
  back, and is waiting to try again.
  """
  @spec await_busy_cleanup(pid()) :: :ok
  def await_busy_cleanup(processor) do
    CommandQueue.wait_until("the processor has found the lease row locked", fn ->
      :sys.get_state(processor).pending_cleanup != nil
    end)
  end
end
