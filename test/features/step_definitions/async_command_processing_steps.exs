defmodule DoubleEntryLedger.Features.StepDefinitions.AsyncCommandProcessingSteps do
  @moduledoc """
  Step definitions for async_command_processing.feature, and the
  enqueue and queue-processing steps other features share.

  Commands are enqueued through `CommandApi.create_from_params/1`, which
  stores them with a `:pending` queue item and returns at once. "The
  command" is the most recently enqueued one, kept as `:command`;
  `:commands` holds every command the scenario enqueued, in order, and
  `:enqueued_params` the params the latest one was enqueued with. An
  enqueued update transaction command is also "the update command",
  kept as `:update_command`.

  Processing does what `InstanceMonitor` does on discovery: acquire the
  ledger's lease, start an `InstanceProcessor` with the grant, and wait
  for it to drain the queue, release the lease and stop normally. It
  runs for `:instance` or, in the addressed variant, for the instance
  with that address; either way only that instance's queue drains. The
  processor's worker is `:command_worker` when a step has set one (a
  mock that fails on purpose), `CommandWorker` otherwise, and its batch
  processor likewise `:batch_processor` or `BatchProcessor`; whether it
  batches at all is the `:batch_enabled` queue setting.

  Processing "exhaustively" repeats that, making every retry of the
  instance due on the database clock after each round, until a round
  leaves no retry scheduled: the queue retries a failing command until
  it is processed or dead-lettered.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import Ecto.Query, only: [from: 2, update: 3, where: 3]

  alias DoubleEntryLedger.Apis.CommandApi
  alias DoubleEntryLedger.{BatchProcessor, CommandQueueItem, JournalEvent, Repo, Transaction}
  alias DoubleEntryLedger.CommandQueue.{InstanceProcessor, Lease}
  alias DoubleEntryLedger.Stores.{CommandStore, InstanceStore}
  alias DoubleEntryLedger.Workers.CommandWorker

  # Rounds `processes the ledger's commands exhaustively` may take before
  # it gives up: a first attempt plus the queue's retries (5 by default)
  # fit with room to spare.
  @max_drain_rounds 20

  step "I enqueue a create transaction command from {string} with idempotency key {string} with entries:",
       %{args: [source, idempk]} = context do
    enqueue!(context, create_transaction_params(context, source, idempk, :posted))
  end

  step "I enqueue a create transaction command from {string} with idempotency key {string} with payload status {atom} with entries:",
       %{args: [source, idempk, status]} = context do
    enqueue!(context, create_transaction_params(context, source, idempk, status))
  end

  step "I enqueue an update transaction command from {string} with idempotency key {string} and update idempotency key {string} to {atom}",
       %{args: [source, idempk, update_idempk, status]} = context do
    context =
      enqueue!(context, %{
        "action" => "update_transaction",
        "source" => source,
        "source_idempk" => idempk,
        "update_idempk" => update_idempk,
        "payload" => %{"status" => status}
      })

    Map.put(context, :update_command, context.command)
  end

  step "I enqueue an update account command from {string} for {string} with description {string}",
       %{args: [source, address, description]} = context do
    enqueue!(context, %{
      "action" => "update_account",
      "source" => source,
      "account_address" => address,
      "payload" => %{"description" => description}
    })
  end

  step "the command queue processes the ledger's commands", context do
    process_queue(context, context.instance.id)
    context
  end

  step "the command queue processes the ledger's commands exhaustively", context do
    drain_with_retries(context, context.instance.id, @max_drain_rounds)
    context
  end

  step "the command queue processes the commands of instance {string}",
       %{args: [address]} = context do
    process_queue(context, instance!(address).id)
    context
  end

  step "the retry becomes due", context do
    query = from(q in CommandQueueItem, where: q.command_id == ^context.command.id)
    assert {1, _} = make_retries_due(query)
    context
  end

  step "the command queue is idle", context do
    registry = DoubleEntryLedger.CommandQueue.Registry
    assert Registry.lookup(registry, context.instance.id) == []
    context
  end

  step "the command is stored with queue item status {atom}",
       %{args: [status]} = context do
    assert reload_command(context).command_queue_item.status == status
    context
  end

  step "the command's queue item status is {atom}", %{args: [status]} = context do
    assert reload_command(context).command_queue_item.status == status
    context
  end

  step "both commands are processed", context do
    assert [_, _] = commands = Enum.map(context.commands, &CommandStore.get_by_id(&1.id))
    assert Enum.map(commands, & &1.command_queue_item.status) == [:processed, :processed]
    context
  end

  step "the command of instance {string} is still pending", %{args: [address]} = context do
    instance_id = instance!(address).id
    assert [command] = Enum.filter(context.commands, &(&1.instance_id == instance_id))
    assert CommandStore.get_by_id(command.id).command_queue_item.status == :pending
    context
  end

  step "the ledger instance has {int} transaction(s)", %{args: [expected]} = context do
    query = from(t in Transaction, where: t.instance_id == ^context.instance.id)
    assert Repo.aggregate(query, :count) == expected
    context
  end

  step "the ledger instance has {int} journal event(s)", %{args: [expected]} = context do
    query = from(j in JournalEvent, where: j.instance_id == ^context.instance.id)
    assert Repo.aggregate(query, :count) == expected
    context
  end

  step "a(n) {atom} transaction exists", %{args: [status]} = context do
    query =
      from(t in Transaction,
        where: t.instance_id == ^context.instance.id and t.status == ^status
      )

    assert Repo.exists?(query)
    context
  end

  step "the journal event links the command to its transaction", context do
    assert [transaction] =
             Repo.all(from(t in Transaction, where: t.instance_id == ^context.instance.id))

    journal_event = Repo.get_by!(JournalEvent, command_id: context.command.id)
    assert journal_event.transaction_id == transaction.id
    context
  end

  # The queue trigger stamps `processing_started_at` with
  # `statement_timestamp()`, so claims made one after another inside the
  # scenario's sandbox transaction still get increasing timestamps.
  step "the commands are processed in queue position order", context do
    ids = Enum.map(context.commands, & &1.id)

    items =
      Repo.all(
        from(q in CommandQueueItem,
          where: q.command_id in ^ids,
          order_by: q.queue_position
        )
      )

    assert Enum.map(items, & &1.status) == Enum.map(ids, fn _ -> :processed end)

    started = Enum.map(items, & &1.processing_started_at)
    assert started == Enum.sort(started, DateTime)
    context
  end

  step "the command store lists the command for the instance", context do
    assert {:ok, {commands, _meta}} = CommandStore.list_for_instance(context.instance)
    assert context.command.id in Enum.map(commands, & &1.id)
    context
  end

  step "the command store returns the command with its queue item", context do
    command =
      CommandStore.get_by_instance_address_and_id(context.instance.address, context.command.id)

    assert %CommandQueueItem{status: :processed} = command.command_queue_item
    context
  end

  step "the transaction status is {atom}", %{args: [status]} = context do
    assert %Transaction{} = transaction = reload_command(context).transaction
    assert transaction.status == status
    context
  end

  defp process_queue(context, instance_id) do
    {:ok, grant, info} = Lease.acquire(instance_id, Lease.owner_id("cucumber"))
    Lease.emit_acquisition_events(grant, info)

    {:ok, pid} =
      InstanceProcessor.start_link(
        instance_id: instance_id,
        grant: grant,
        worker: Map.get(context, :command_worker, CommandWorker),
        batch_processor: Map.get(context, :batch_processor, BatchProcessor)
      )

    ref = Process.monitor(pid)

    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
  end

  defp drain_with_retries(_context, instance_id, 0) do
    flunk("instance #{instance_id} still had a retry scheduled after #{@max_drain_rounds} rounds")
  end

  defp drain_with_retries(context, instance_id, rounds) do
    process_queue(context, instance_id)

    case make_retries_due(from(q in CommandQueueItem, where: q.instance_id == ^instance_id)) do
      {0, _} -> :ok
      {_due, _} -> drain_with_retries(context, instance_id, rounds - 1)
    end
  end

  # Moves the retry deadline of every `:failed` or `:occ_timeout` row in
  # `query` one second into the database clock's past, which is what the
  # claim compares it to.
  # Besides retries, a batch defers a command it must not apply yet (a
  # duplicate, an update behind its create) as `:pending` with a deadline;
  # that deferral comes due the same way.
  defp make_retries_due(query) do
    query
    |> where(
      [q],
      q.status in [:failed, :occ_timeout] or
        (q.status == :pending and not is_nil(q.next_retry_after))
    )
    |> update([q],
      set: [
        next_retry_after: fragment("timezone('UTC', statement_timestamp()) - interval '1 second'")
      ]
    )
    |> Repo.update_all([])
  end

  defp instance!(address) do
    instance = InstanceStore.get_by_address(address)
    assert instance != nil, "no ledger instance #{inspect(address)}"
    instance
  end

  defp create_transaction_params(context, source, idempk, status) do
    %{
      "action" => "create_transaction",
      "source" => source,
      "source_idempk" => idempk,
      "payload" => %{"status" => status, "entries" => entries(context.datatable.maps)}
    }
  end

  # `entries/1` and `enqueue!/2` are public for `BatchProcessingSteps`,
  # which enqueues through the same path.
  @doc false
  def entries(rows) do
    Enum.map(rows, fn row ->
      %{
        "account_address" => row["account"],
        "amount" => String.to_integer(row["amount"]),
        "currency" => row["currency"]
      }
    end)
  end

  @doc false
  def enqueue!(context, params) do
    params = Map.put(params, "instance_address", context.instance.address)
    assert {:ok, command} = CommandApi.create_from_params(params)

    context
    |> Map.put(:command, command)
    |> Map.put(:enqueued_params, params)
    |> Map.update(:commands, [command], &(&1 ++ [command]))
  end

  defp reload_command(context) do
    command = CommandStore.get_by_id(context.command.id)
    assert command != nil, "command #{context.command.id} is not stored"
    command
  end
end
