defmodule DoubleEntryLedger.Features.StepDefinitions.CommandIdempotencySteps do
  @moduledoc """
  Step definitions for command_idempotency.feature: resending a command,
  counting the stored copies of it, and the pending transaction lookup.

  "The same command" is the one last enqueued through the shared steps
  in `AsyncCommandProcessingSteps`, resent with its `:enqueued_params`.
  The resend may be refused, so its result is recorded as
  `:enqueue_result`; a command it stores joins `:commands`. "The same
  transaction" is the one last created through `I create a ...
  transaction of ...` in `TransactionPostingSteps`, resent with its
  `:transaction_params` and recorded as `:transaction_result`.

  "N commands are stored" counts the instance's commands carrying the
  source and idempotency key of the last enqueued command, so the
  Background's account commands never count.

  The pending transaction lookup is keyed by instance, source and
  idempotency key; "the transaction" it holds is the one created by the
  scenario's first `I create a ... transaction of ...` command, which
  later update steps do not replace.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import Ecto.Query, only: [from: 2]

  alias DoubleEntryLedger.Apis.CommandApi
  alias DoubleEntryLedger.{Command, CommandQueueItem, PendingTransactionLookup, Repo, Transaction}
  alias DoubleEntryLedger.Stores.CommandStore

  step "I enqueue the same command again", context do
    result = CommandApi.create_from_params(context.enqueued_params)

    context
    |> Map.put(:enqueue_result, result)
    |> remember_command(result)
  end

  step "I create the same transaction again", context do
    result = CommandApi.process_from_params(context.transaction_params)
    Map.put(context, :transaction_result, result)
  end

  step "the duplicate is rejected with reason {string}", %{args: [reason]} = context do
    assert context.enqueue_result == {:error, String.to_existing_atom(reason)}
    context
  end

  step "{int} command(s) is/are stored", %{args: [expected]} = context do
    %{"source" => source, "source_idempk" => idempk} = context.enqueued_params

    commands =
      Repo.all(from(c in Command, where: c.instance_id == ^context.instance.id))
      |> Enum.filter(&match?(%{source: ^source, source_idempk: ^idempk}, &1.command_map))

    assert length(commands) == expected
    context
  end

  # The duplicate's idempotency key is refused when it is processed, and the
  # queue dead-letters it at once rather than retrying. A batch that held
  # both copies first defers the second, so its refusal may follow an
  # earlier "duplicate in batch" error.
  step "exactly one of the commands is processed", context do
    items =
      context.commands
      |> Enum.map(&CommandStore.get_by_id(&1.id).command_queue_item)
      |> Enum.sort_by(& &1.status)

    assert [
             %CommandQueueItem{status: :dead_letter, retry_count: 0, errors: [error | _earlier]},
             %CommandQueueItem{status: :processed}
           ] = items

    assert error["message"] =~ ~r/idempotency violation/i
    context
  end

  step "the pending transaction lookup holds the transaction", context do
    transaction = created_transaction(context)

    assert %PendingTransactionLookup{transaction_id: transaction_id} = lookup(context)
    assert transaction_id == transaction.id
    context
  end

  step "the pending transaction lookup no longer holds the transaction", context do
    transaction = created_transaction(context)

    assert lookup(context) == nil

    assert Repo.all(
             from(ptl in PendingTransactionLookup, where: ptl.transaction_id == ^transaction.id)
           ) == []

    context
  end

  defp remember_command(context, {:ok, command}) do
    context
    |> Map.put(:command, command)
    |> Map.update(:commands, [command], &(&1 ++ [command]))
  end

  defp remember_command(context, _error), do: context

  defp created_transaction(context) do
    [create_command | _updates] = context.transaction_commands
    assert %Transaction{} = transaction = CommandStore.get_by_id(create_command.id).transaction
    transaction
  end

  defp lookup(context) do
    %{"source" => source, "source_idempk" => idempk} = context.transaction_key

    Repo.get_by(PendingTransactionLookup,
      instance_id: context.instance.id,
      source: source,
      source_idempk: idempk
    )
  end
end
