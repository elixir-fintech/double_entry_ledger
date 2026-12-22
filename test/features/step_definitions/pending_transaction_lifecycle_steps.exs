defmodule DoubleEntryLedger.Features.StepDefinitions.PendingTransactionLifecycleSteps do
  @moduledoc """
  Step definitions for pending_transaction_lifecycle.feature.

  The update-dependency scenarios enqueue their commands through
  `CommandApi.create_from_params/1` and keep them as `:create_command`
  and `:update_command`. An update whose create command has not been
  processed is returned to `:pending`; one whose create command is
  dead-lettered or missing is dead-lettered itself. To process the
  update before its create command, the steps run single commands
  through `CommandWorker.process_command_with_id/2`, which takes the
  ledger's lease itself, instead of letting the queue pick them in
  queue order.

  A create command dead-letters when an entry names an account that
  does not exist: the worker cannot build the transaction and does not
  retry.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import Ecto.Query, only: [from: 2]

  alias DoubleEntryLedger.Apis.CommandApi
  alias DoubleEntryLedger.{Command, JournalEvent, Repo}
  alias DoubleEntryLedger.Stores.CommandStore
  alias DoubleEntryLedger.Workers.CommandWorker

  @source "checkout"

  step "an update command enqueued before its create command completes", context do
    create_command = enqueue_create!(context, "order-1", "cash:eur")
    update_command = enqueue_update!(context, "order-1")

    assert {:error, %Command{}} = CommandWorker.process_command_with_id(update_command.id)
    assert queue_status(update_command) == :pending

    context
    |> Map.put(:create_command, create_command)
    |> Map.put(:update_command, update_command)
  end

  step "the create command completes successfully", context do
    assert {:ok, _transaction, _command} =
             CommandWorker.process_command_with_id(context.create_command.id)

    context
  end

  step "a create command that dead-letters", context do
    Map.put(context, :create_command, enqueue_create!(context, "order-dead", "ghost:eur"))
  end

  step "an update command for it", context do
    Map.put(context, :update_command, enqueue_update!(context, "order-dead"))
  end

  step "the update command is processed", context do
    assert queue_status(context.update_command) == :processed
    context
  end

  step "the update command is dead-lettered", context do
    assert queue_status(context.update_command) == :dead_letter
    context
  end

  step ~s(a "transaction created" journal event exists for that transaction), context do
    assert Enum.any?(journal_events_of_transaction(context), fn event ->
             event.command_map.action == :create_transaction
           end)

    context
  end

  step ~s(a "transaction posted" journal event exists for that transaction), context do
    assert Enum.any?(journal_events_of_transaction(context), fn event ->
             event.command_map.action == :update_transaction and
               event.command_map.payload.status == :posted
           end)

    context
  end

  defp enqueue_create!(context, idempk, account) do
    enqueue!(context, %{
      "action" => "create_transaction",
      "source" => @source,
      "source_idempk" => idempk,
      "payload" => %{
        "status" => :pending,
        "entries" => [
          %{"account_address" => account, "amount" => 20_000, "currency" => "EUR"},
          %{"account_address" => "capital:eur", "amount" => 20_000, "currency" => "EUR"}
        ]
      }
    })
  end

  defp enqueue_update!(context, idempk) do
    enqueue!(context, %{
      "action" => "update_transaction",
      "source" => @source,
      "source_idempk" => idempk,
      "update_idempk" => idempk <> "-post",
      "payload" => %{"status" => :posted}
    })
  end

  defp enqueue!(context, params) do
    params = Map.put(params, "instance_address", context.instance.address)
    assert {:ok, command} = CommandApi.create_from_params(params)
    command
  end

  defp queue_status(command) do
    CommandStore.get_by_id(command.id).command_queue_item.status
  end

  # "That transaction" is the one the scenario's last command wrote.
  defp journal_events_of_transaction(context) do
    transaction = CommandStore.get_by_id(context.command.id).transaction
    Repo.all(from(j in JournalEvent, where: j.transaction_id == ^transaction.id))
  end
end
