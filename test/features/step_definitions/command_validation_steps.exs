defmodule DoubleEntryLedger.Features.StepDefinitions.CommandValidationSteps do
  @moduledoc """
  Step definitions for command_validation.feature, and the
  instance-addressed enqueue step instance_isolation.feature shares.

  These steps may fail, so they record their result for a later `Then`
  to judge: enqueued commands (`CommandApi.create_from_params/1`) as
  `:enqueue_result`, synchronously processed ones
  (`CommandApi.process_from_params/2`) as `:sync_result`. Each also
  records the stored command and queue item counts beforehand as
  `:stored_counts`, because the Background's account creations already
  store commands: "nothing stored" means those counts did not change.

  Steps without an entries table send a balanced built-in payload, so
  the field under test is the only thing wrong with the command.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias DoubleEntryLedger.Apis.CommandApi
  alias DoubleEntryLedger.{Command, CommandQueueItem, Repo}
  alias DoubleEntryLedger.Command.TransactionCommandMap

  @entries [
    %{"account_address" => "cash:eur", "amount" => 100_000, "currency" => "EUR"},
    %{"account_address" => "capital:eur", "amount" => 100_000, "currency" => "EUR"}
  ]

  step "I enqueue a command with action {string}", %{args: [action]} = context do
    params =
      context
      |> transaction_params("back-office", @entries)
      |> Map.merge(%{"action" => action, "source_idempk" => "cap-1"})

    enqueue(context, params)
  end

  step "I enqueue a command without an action", context do
    params =
      context
      |> transaction_params("back-office", @entries)
      |> Map.put("source_idempk", "cap-1")

    enqueue(context, params)
  end

  step "I enqueue a create transaction command from {string} without an idempotency key",
       %{args: [source]} = context do
    params =
      context
      |> transaction_params(source, @entries)
      |> Map.put("action", "create_transaction")

    enqueue(context, params)
  end

  step "I enqueue a create transaction command from {string} with idempotency key {string}",
       %{args: [source, idempk]} = context do
    params =
      context
      |> transaction_params(source, @entries)
      |> Map.merge(%{"action" => "create_transaction", "source_idempk" => idempk})

    enqueue(context, params)
  end

  step "I enqueue an update transaction command from {string} with idempotency key {string} without an update idempotency key",
       %{args: [source, idempk]} = context do
    enqueue(context, %{
      "instance_address" => context.instance.address,
      "action" => "update_transaction",
      "source" => source,
      "source_idempk" => idempk,
      "payload" => %{"status" => "posted"}
    })
  end

  step "I enqueue a create transaction command for instance {string} from {string} with idempotency key {string} with entries:",
       %{args: [instance_address, source, idempk]} = context do
    params = %{
      "instance_address" => instance_address,
      "action" => "create_transaction",
      "source" => source,
      "source_idempk" => idempk,
      "payload" => %{"status" => "posted", "entries" => entries(context.datatable.maps)}
    }

    context = enqueue(context, params)
    remember_command(context, context.enqueue_result)
  end

  step "I enqueue a create account command from {string} with an empty payload",
       %{args: [source]} = context do
    enqueue(context, %{
      "instance_address" => context.instance.address,
      "action" => "create_account",
      "source" => source,
      "payload" => %{}
    })
  end

  step "I synchronously process a create transaction command from {string} with idempotency key {string} with error mode {string} with entries:",
       %{args: [source, idempk, mode]} = context do
    params =
      context
      |> transaction_params(source, entries(context.datatable.maps))
      |> Map.merge(%{"action" => "create_transaction", "source_idempk" => idempk})

    opts = [on_error: String.to_existing_atom(mode)]
    attempt(context, :sync_result, fn -> CommandApi.process_from_params(params, opts) end)
  end

  step "the command is rejected with reason {string}", %{args: [reason]} = context do
    assert context.enqueue_result == {:error, String.to_existing_atom(reason)}
    context
  end

  # Command-map validation nests payload errors under `:payload`; an
  # unknown instance fails on the `Command` changeset itself. Either way
  # the field is a top-level or a payload error key.
  step "the command is rejected for {string}", %{args: [field]} = context do
    assert {:error, %Ecto.Changeset{} = changeset} = context.enqueue_result

    errors = Ecto.Changeset.traverse_errors(changeset, fn {message, _opts} -> message end)

    assert String.to_existing_atom(field) in error_fields(errors),
           "expected a #{field} error, got: #{inspect(errors)}"

    context
  end

  step "no command is stored", context do
    assert stored_counts() == context.stored_counts
    context
  end

  step "the command fails without being stored", context do
    assert {:error, %Ecto.Changeset{data: %TransactionCommandMap{}}} = context.sync_result
    assert stored_counts() == context.stored_counts
    context
  end

  defp transaction_params(context, source, entries) do
    %{
      "instance_address" => context.instance.address,
      "source" => source,
      "payload" => %{"status" => "posted", "entries" => entries}
    }
  end

  defp entries(rows) do
    Enum.map(rows, fn row ->
      %{
        "account_address" => row["account"],
        "amount" => String.to_integer(row["amount"]),
        "currency" => row["currency"]
      }
    end)
  end

  defp enqueue(context, params) do
    attempt(context, :enqueue_result, fn -> CommandApi.create_from_params(params) end)
  end

  defp attempt(context, key, fun) do
    context
    |> Map.put(:stored_counts, stored_counts())
    |> Map.put(key, fun.())
  end

  defp remember_command(context, {:ok, command}) do
    context
    |> Map.put(:command, command)
    |> Map.update(:commands, [command], &(&1 ++ [command]))
  end

  defp remember_command(context, _error), do: context

  defp stored_counts do
    {Repo.aggregate(Command, :count), Repo.aggregate(CommandQueueItem, :count)}
  end

  defp error_fields(errors) do
    payload_errors = Map.get(errors, :payload, %{})
    Map.keys(errors) ++ Map.keys(payload_errors)
  end
end
