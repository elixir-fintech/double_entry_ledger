defmodule DoubleEntryLedger.Features.StepDefinitions.BatchProcessingSteps do
  @moduledoc """
  Step definitions for batch_processing.feature.

  An `InstanceProcessor` reads `:batch_enabled` and `:batch_size` from
  the `:command_queue` settings on every dispatch round and takes no
  option for either, so the steps that switch batching on or size a
  batch merge the value into the application environment with
  `LeaseFixtures.put_queue_config/1`, which puts the original back in
  an `on_exit`. Features are not async, so no other test sees the
  change. Batching is therefore on for these scenarios whatever the
  `BATCH` environment variable says.

  Commands are enqueued and processed through the shared steps in
  `AsyncCommandProcessingSteps`. "A batch that hits an unexpected
  database error" hands the processor `DbErrorBatchProcessor` as its
  `:batch_processor` — the injection `InstanceProcessorTest` uses — which
  reports the batch it was given to the scenario process and returns a
  database error, so the processor falls back to the single-command
  path for those commands.

  The crash-cleanup scenario works one level below the processor: it
  claims the commands as the processor claims a batch, lets a batch
  task under the processor's `WorkerSupervisor` crash, and runs the
  cleanup the processor runs after a crashed batch
  (`Cleanup.perform/2` with a `:fallback_to_single` revert). Driving a
  real processor instead would put the reverted commands straight back
  through the single-command path, so "back to pending" could not be
  observed.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import ExUnit.CaptureLog, only: [capture_log: 1]
  import Ecto.Query, only: [from: 2]

  alias DoubleEntryLedger.CommandQueue.{Cleanup, Lease, Scheduling}
  alias DoubleEntryLedger.{CommandQueueItem, LeaseFixtures, Repo}
  alias DoubleEntryLedger.Features.StepDefinitions.AsyncCommandProcessingSteps
  alias DoubleEntryLedger.Features.Support.Telemetry
  alias DoubleEntryLedger.Stores.{CommandStore, InstanceStore}

  @observer :batch_processing_steps_observer
  @other_processor "another-processor"

  defmodule DbErrorBatchProcessor do
    @moduledoc false

    # Stands in for `BatchProcessor`: the batched write fails with a
    # database error that is neither a lease error nor a stale entry,
    # the case the processor answers by processing the batch's commands
    # one at a time.
    def run_batch(commands, _repo \\ DoubleEntryLedger.Repo) do
      send(:batch_processing_steps_observer, {:batch_run, Enum.map(commands, & &1.id)})
      {:error, %Postgrex.Error{message: "simulated unexpected database error"}}
    end
  end

  step "a ledger instance with batching enabled", context do
    {:ok, instance} = InstanceStore.create(%{address: "cucumber:ledger"})
    :ok = LeaseFixtures.put_queue_config(batch_enabled: true)
    Map.put(context, :instance, instance)
  end

  step "batching is switched off", context do
    :ok = LeaseFixtures.put_queue_config(batch_enabled: false)
    context
  end

  step "batching is switched on at runtime", context do
    :ok = LeaseFixtures.put_queue_config(batch_enabled: true)
    context
  end

  step "the batch size is {int}", %{args: [size]} = context do
    :ok = LeaseFixtures.put_queue_config(batch_size: size)
    context
  end

  step "I enqueue {int} create transaction commands from {string}",
       %{args: [count, source]} = context do
    enqueue_payments!(context, source, count)
  end

  step "I enqueue a create account command from {string} with payload:",
       %{args: [source]} = context do
    payload = Map.new(context.datatable.maps, &{&1["field"], &1["value"]})

    AsyncCommandProcessingSteps.enqueue!(context, %{
      "action" => "create_account",
      "source" => source,
      "payload" => payload
    })
  end

  step "I enqueue an update transaction command from {string} with idempotency key {string} and update idempotency key {string} with entries:",
       %{args: [source, idempk, update_idempk]} = context do
    entries = AsyncCommandProcessingSteps.entries(context.datatable.maps)

    context =
      AsyncCommandProcessingSteps.enqueue!(context, %{
        "action" => "update_transaction",
        "source" => source,
        "source_idempk" => idempk,
        "update_idempk" => update_idempk,
        "payload" => %{"status" => :pending, "entries" => entries}
      })

    Map.put(context, :update_command, context.command)
  end

  step "a(n) {string} telemetry event is emitted for {int} command(s)",
       %{args: [name, count]} = context do
    event = Telemetry.event_named(name)
    ref = context.telemetry_ref

    assert_received {:telemetry_event, ^ref, ^event, %{batch_size: ^count}, _metadata}
    context
  end

  step "no {string} telemetry event was emitted", %{args: [name]} = context do
    event = Telemetry.event_named(name)
    ref = context.telemetry_ref

    refute_received {:telemetry_event, ^ref, ^event, _measurements, _metadata}
    context
  end

  # Every batch the scenario processed, by the number of commands it held.
  step "the {string} telemetry events were for {int} and {int} commands",
       %{args: [name, first, second]} = context do
    sizes = name |> Telemetry.event_named() |> received_batch_sizes(context.telemetry_ref)

    assert Enum.sort(sizes) == Enum.sort([first, second])
    context
  end

  step "all {int} commands are processed", %{args: [count]} = context do
    assert queue_statuses(context) == List.duplicate(:processed, count)
    context
  end

  step "the command with idempotency key {string} is dead-lettered",
       %{args: [idempk]} = context do
    assert queue_item_by_idempk(context, idempk).status == :dead_letter
    context
  end

  step "the command with idempotency key {string} is processed", %{args: [idempk]} = context do
    assert queue_item_by_idempk(context, idempk).status == :processed
    context
  end

  step "a batch of compatible commands that hits an unexpected database error", context do
    Process.register(self(), @observer)

    context
    |> enqueue_payments!("billing", 2)
    |> Map.put(:batch_processor, DbErrorBatchProcessor)
  end

  # The batch was attempted once, with every command, and each command
  # then went through the single-command worker, whose process span —
  # unlike the spans a batch reports for its commands — carries no
  # `:batch_size`. The Background's account commands report spans too,
  # so only transaction commands count.
  step "the commands are processed one at a time", context do
    ids = Enum.map(context.commands, & &1.id)

    assert_received {:batch_run, ^ids}
    refute_received {:batch_run, _ids}

    spans =
      context.telemetry_ref
      |> command_process_stops()
      |> Enum.filter(&(&1.action == :create_transaction))

    assert length(spans) == length(ids)
    assert Enum.all?(spans, &(not Map.has_key?(&1, :batch_size)))
    context
  end

  step "every command reaches a terminal queue item status", context do
    assert Enum.all?(queue_statuses(context), &(&1 in [:processed, :dead_letter]))
    context
  end

  # A command a batch defers behind another of the same batch waits as
  # `:pending` with a retry deadline one second out on the database
  # clock. Moves every such deadline of the instance one second into the
  # past, as `the retry becomes due` does for a failed command.
  step "the deferred commands become due", context do
    query =
      from(q in CommandQueueItem,
        where:
          q.instance_id == ^context.instance.id and q.status == :pending and
            not is_nil(q.next_retry_after),
        update: [
          set: [
            next_retry_after:
              fragment("timezone('UTC', statement_timestamp()) - interval '1 second'")
          ]
        ]
      )

    assert {deferred, _} = Repo.update_all(query, [])
    assert deferred > 0, "no command of the instance is deferred"
    context
  end

  step "a batch of claimed commands whose task crashes", context do
    context = enqueue_payments!(context, "billing", 3)
    {:ok, grant, _info} = Lease.acquire(context.instance.id, Lease.owner_id("cucumber"))

    claimed =
      context.commands
      |> Enum.map(& &1.id)
      |> Scheduling.load_commands()
      |> Scheduling.claim_batch_for_processing(grant)

    assert length(claimed) == 3

    capture_log(fn ->
      {:ok, pid} =
        Task.Supervisor.start_child(DoubleEntryLedger.CommandQueue.WorkerSupervisor, fn ->
          raise "batch task crashed"
        end)

      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, {%RuntimeError{}, _stacktrace}}, 5_000
    end)

    context
    |> Map.put(:grant, grant)
    |> Map.put(:claimed_commands, claimed)
  end

  step "one of the commands is now owned by another processor", context do
    [taken | owned] = context.claimed_commands

    taken.command_queue_item
    |> Ecto.Changeset.change(processor_id: @other_processor)
    |> Repo.update!()

    context
    |> Map.put(:taken_command, taken)
    |> Map.put(:owned_commands, owned)
  end

  step "the processor cleans up after the batch", context do
    ids = Enum.map(context.claimed_commands, & &1.id)
    result = Cleanup.perform({:revert, ids, :fallback_to_single}, context.grant)
    Map.put(context, :cleanup_result, result)
  end

  step "the commands it still owns are back to pending", context do
    owned_ids = Enum.map(context.owned_commands, & &1.id)

    assert {:ok, ^owned_ids} = context.cleanup_result
    assert Enum.map(owned_ids, &queue_item!(&1).status) == [:pending, :pending]
    context
  end

  step "the command owned by the other processor is untouched", context do
    assert %{status: :processing, processor_id: @other_processor} =
             queue_item!(context.taken_command.id)

    context
  end

  # `count` posted payments of 10000 EUR from "cash:eur" to
  # "capital:eur", each with its own idempotency key. Public for
  # `QueueCoordinationSteps`, which enqueues them on other ledgers too.
  @doc false
  def enqueue_payments!(context, source, count) do
    Enum.reduce(1..count, context, fn n, acc ->
      AsyncCommandProcessingSteps.enqueue!(acc, %{
        "action" => "create_transaction",
        "source" => source,
        "source_idempk" => "#{source}-#{n}",
        "payload" => %{
          "status" => :posted,
          "entries" => [
            %{"account_address" => "cash:eur", "amount" => 10_000, "currency" => "EUR"},
            %{"account_address" => "capital:eur", "amount" => 10_000, "currency" => "EUR"}
          ]
        }
      })
    end)
  end

  defp queue_statuses(context) do
    Enum.map(context.commands, &queue_item!(&1.id).status)
  end

  defp queue_item_by_idempk(context, idempk) do
    assert [command] = Enum.filter(context.commands, &(&1.command_map.source_idempk == idempk))
    queue_item!(command.id)
  end

  defp queue_item!(command_id) do
    command = CommandStore.get_by_id(command_id)
    assert command != nil, "command #{command_id} is not stored"
    command.command_queue_item
  end

  # The metadata of every command process stop event the scenario has
  # captured and not yet taken.
  defp command_process_stops(ref, acc \\ []) do
    receive do
      {:telemetry_event, ^ref, [:double_entry_ledger, :command, :process, :stop], _measurements,
       metadata} ->
        command_process_stops(ref, [metadata | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp received_batch_sizes(event, ref) do
    receive do
      {:telemetry_event, ^ref, ^event, %{batch_size: size}, _metadata} ->
        [size | received_batch_sizes(event, ref)]
    after
      0 -> []
    end
  end
end
