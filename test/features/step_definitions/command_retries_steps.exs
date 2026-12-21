defmodule DoubleEntryLedger.Features.StepDefinitions.CommandRetriesSteps do
  @moduledoc """
  Step definitions for command_retries.feature's failing commands and
  their queue item assertions. Processing goes through the shared queue
  steps in `AsyncCommandProcessingSteps`.

  Every "enqueued command" here is the same posted transaction of 100000
  EUR from "cash:eur" to "capital:eur", enqueued through
  `CommandApi.create_from_params/1` and kept as `:command`, the way the
  shared enqueue steps keep theirs.

  A command that fails on purpose is processed by
  `DoubleEntryLedger.MockCommandWorker`, which the steps put in
  `:command_worker` for the queue to hand to its `InstanceProcessor`, the
  injection `InstanceProcessorTest` uses. The mock claims the command
  first, as `CommandWorker` would, so the failure strikes a claimed row:

    * an unexpected exception raises in the worker task, crashing it;
    * a worker task crash exits the task;
    * an optimistic concurrency conflict runs the real
      `CreateTransactionCommand` against `DoubleEntryLedger.MockRepo`,
      whose `insert/1` raises `Ecto.StaleEntryError` on every attempt,
      the conflict `CreateTransactionCommandTest` injects;
    * a failure after writing runs the same worker against a `MockRepo`
      whose `insert/1` really inserts the transaction, with its entries
      and their accounts' new balances, inside the processing database
      transaction, sends the inserted transaction to the scenario
      process and then raises, crashing the task mid-write.

  Mox expectations belong to the scenario's process; the processor's
  worker tasks are allowed in lazily, through whichever processor is
  registered for the instance when the mock is called, since each
  processing round starts a new one.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import Ecto.Query, only: [from: 2]

  alias DoubleEntryLedger.Apis.CommandApi
  alias DoubleEntryLedger.CommandQueue.{InstanceProcessor, Scheduling}

  alias DoubleEntryLedger.{
    CommandQueueItem,
    Entry,
    LeaseFixtures,
    MockCommandWorker,
    MockRepo,
    Repo,
    Transaction
  }

  alias DoubleEntryLedger.Stores.CommandStore
  alias DoubleEntryLedger.Workers.CommandWorker
  alias DoubleEntryLedger.Workers.CommandWorker.CreateTransactionCommand

  step "an enqueued command whose processing raises an unexpected exception", context do
    Mox.stub(MockCommandWorker, :process_command_with_id, &claim_and_raise/2)
    context |> enqueue_payment!() |> use_mock_worker()
  end

  step "an enqueued command that always fails with an unexpected exception", context do
    Mox.stub(MockCommandWorker, :process_command_with_id, &claim_and_raise/2)
    context |> enqueue_payment!() |> use_mock_worker()
  end

  # Mox runs expectations before it falls back to the stub.
  step "an enqueued command that fails once with an unexpected exception", context do
    Mox.expect(MockCommandWorker, :process_command_with_id, &claim_and_raise/2)

    Mox.stub(
      MockCommandWorker,
      :process_command_with_id,
      &CommandWorker.process_command_with_id/2
    )

    context |> enqueue_payment!() |> use_mock_worker()
  end

  step "an enqueued command whose worker task crashes", context do
    Mox.stub(MockCommandWorker, :process_command_with_id, &claim_and_exit/2)
    context |> enqueue_payment!() |> use_mock_worker()
  end

  step "an enqueued command that hits an optimistic concurrency conflict", context do
    Mox.stub(MockRepo, :insert, fn changeset ->
      raise Ecto.StaleEntryError, action: :insert, changeset: changeset
    end)

    Mox.stub(MockRepo, :transaction, &Repo.transaction/1)
    Mox.stub(MockCommandWorker, :process_command_with_id, &claim_and_process_with_mock_repo/2)
    context |> enqueue_payment!() |> use_mock_worker()
  end

  step "an enqueued command whose processing fails after writing its transaction", context do
    scenario = self()

    Mox.stub(MockRepo, :insert, fn changeset ->
      {:ok, transaction} = Repo.insert(changeset)
      send(scenario, {:written_before_failure, transaction})
      raise "unexpected failure after writing transaction #{transaction.id}"
    end)

    Mox.stub(MockRepo, :transaction, &Repo.transaction/1)
    Mox.stub(MockCommandWorker, :process_command_with_id, &claim_and_process_with_mock_repo/2)
    context |> enqueue_payment!() |> use_mock_worker()
  end

  step "a failed command whose retry deadline is still in the future", context do
    context = enqueue_payment!(context)
    postpone_retry!(context.command)
    context
  end

  step "the queue item records the failure", context do
    assert [%{"message" => message} | _] = queue_item(context).errors
    assert message =~ ~r/\S/
    context
  end

  step "the command was retried {int} time(s)", %{args: [expected]} = context do
    assert queue_item(context).retry_count == expected
    context
  end

  step "the queue item has a retry scheduled", context do
    assert_retry_scheduled(context)
  end

  step "the command has a retry scheduled", context do
    assert_retry_scheduled(context)
  end

  step "the command was not claimed", context do
    assert %CommandQueueItem{processor_id: nil, processing_started_at: nil, retry_count: 0} =
             queue_item(context)

    context
  end

  # The written transaction, as the worker saw it inside its database
  # transaction, must hold both entries and both accounts' raised posted
  # balances, so the failure struck after writing had started; none of
  # its rows may outlive the rollback.
  step "the transaction written before the failure was rolled back", context do
    assert_received {:written_before_failure, %Transaction{id: id, entries: entries}}
    assert [%Entry{}, %Entry{}] = entries
    assert Enum.map(entries, & &1.account.posted.amount) == [100_000, 100_000]

    entry_ids = Enum.map(entries, & &1.id)
    assert Repo.get(Transaction, id) == nil
    assert Repo.all(from(e in Entry, where: e.id in ^entry_ids)) == []
    context
  end

  # Marks the command failed with its retry due in an hour. Public for
  # `QueueCoordinationSteps`.
  @doc false
  def postpone_retry!(command) do
    assert {1, _} =
             Repo.update_all(
               from(q in CommandQueueItem,
                 where: q.command_id == ^command.id,
                 update: [
                   set: [
                     status: :failed,
                     next_retry_after:
                       fragment("timezone('UTC', statement_timestamp()) + interval '1 hour'")
                   ]
                 ]
               ),
               []
             )

    :ok
  end

  # The deadline is judged the way the claim judges it, on the database
  # clock, so a nil or elapsed `next_retry_after` both fail.
  defp assert_retry_scheduled(context) do
    query =
      from(q in CommandQueueItem,
        where:
          q.command_id == ^context.command.id and
            q.next_retry_after > fragment("timezone('UTC', statement_timestamp())")
      )

    assert Repo.exists?(query), "the command has no retry scheduled in the future"
    context
  end

  defp claim_and_raise(command_id, grant) do
    {:ok, _claimed} = Scheduling.claim_command_for_processing(command_id, grant)
    raise "unexpected failure while processing command #{command_id}"
  end

  defp claim_and_exit(command_id, grant) do
    {:ok, _claimed} = Scheduling.claim_command_for_processing(command_id, grant)
    exit(:worker_crashed)
  end

  defp claim_and_process_with_mock_repo(command_id, grant) do
    {:ok, claimed} = Scheduling.claim_command_for_processing(command_id, grant)
    CreateTransactionCommand.process(claimed, MockRepo)
  end

  # The mock is the per-command worker, which the batch path never calls, so
  # these scenarios pin the per-command path even under `BATCH=on`, as
  # `InstanceProcessorTest` does.
  defp use_mock_worker(context) do
    :ok = LeaseFixtures.put_queue_config(batch_enabled: false)
    instance_id = context.instance.id
    processor = fn -> GenServer.whereis(InstanceProcessor.via_tuple(instance_id)) end

    Mox.allow(MockCommandWorker, self(), processor)
    Mox.allow(MockRepo, self(), processor)
    Map.put(context, :command_worker, MockCommandWorker)
  end

  defp enqueue_payment!(context) do
    params = %{
      "action" => "create_transaction",
      "instance_address" => context.instance.address,
      "source" => "billing",
      "source_idempk" => "retry-1",
      "payload" => %{
        "status" => :posted,
        "entries" => [
          %{"account_address" => "cash:eur", "amount" => 100_000, "currency" => "EUR"},
          %{"account_address" => "capital:eur", "amount" => 100_000, "currency" => "EUR"}
        ]
      }
    }

    assert {:ok, command} = CommandApi.create_from_params(params)

    context
    |> Map.put(:command, command)
    |> Map.update(:commands, [command], &(&1 ++ [command]))
  end

  defp queue_item(context) do
    command = CommandStore.get_by_id(context.command.id)
    assert command != nil, "command #{context.command.id} is not stored"
    command.command_queue_item
  end
end
