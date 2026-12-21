defmodule DoubleEntryLedger.Features.StepDefinitions.AvailableBalancesSteps do
  @moduledoc """
  Step definitions for available_balances.feature, and the synchronous
  "transaction with entries" steps other features share.

  Transactions go through `CommandApi.process_from_params/1`, so through
  the full command pipeline. Entry amounts in a table are signed
  relative to each account's normal balance, as the API takes them.

  A `Given`/plain `When` step must succeed and records its command as
  `:command`, so `the transaction status is {atom}` can follow it; a
  created transaction's source and idempotency key are kept as
  `:transaction_key`, which "the pending transaction" refers to.
  "I attempt to ..." steps record their result as `:transaction_result`
  or `:transaction_update_result` for a later `Then` to judge.

  A rejected limit check comes back as a `TransactionCommandMap`
  changeset with the message nested under the offending entry, so the
  rejection steps look for the text anywhere in the changeset's errors.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias DoubleEntryLedger.Apis.CommandApi
  alias DoubleEntryLedger.Command

  @source "cucumber"

  step "I create a(n) {atom} transaction with entries:", %{args: [status]} = context do
    {key, params} = create_params(context, status)
    assert {:ok, _transaction, command} = CommandApi.process_from_params(params)

    context
    |> Map.put(:transaction_key, key)
    |> Map.put(:command, command)
  end

  step "I attempt to create a(n) {atom} transaction with entries:",
       %{args: [status]} = context do
    {_key, params} = create_params(context, status)
    Map.put(context, :transaction_result, CommandApi.process_from_params(params))
  end

  step "I attempt to create a(n) {atom} transaction in the first ledger instance with entries:",
       %{args: [status]} = context do
    {_key, params} = create_params(%{context | instance: context.first_instance}, status)
    Map.put(context, :transaction_result, CommandApi.process_from_params(params))
  end

  step "I concurrently create {int} {atom} transactions with entries:",
       %{args: [count, status]} = context do
    results =
      1..count
      |> Enum.map(fn _ -> create_params(context, status) end)
      |> Enum.map(fn {_key, params} -> Task.async(CommandApi, :process_from_params, [params]) end)
      |> Task.await_many(10_000)

    Map.put(context, :concurrent_results, results)
  end

  step "I post the pending transaction", context do
    update!(context, %{"status" => :posted})
  end

  step "I archive the pending transaction", context do
    update!(context, %{"status" => :archived})
  end

  step "I update the pending transaction with entries:", context do
    update!(context, %{"status" => :pending, "entries" => entries(context)})
  end

  step "I post the pending transaction with entries:", context do
    update!(context, %{"status" => :posted, "entries" => entries(context)})
  end

  step "I update the pending transaction with update idempotency key {string} with entries:",
       %{args: [update_idempk]} = context do
    update!(context, %{"status" => :pending, "entries" => entries(context)}, update_idempk)
  end

  step "I attempt to post that transaction again", context do
    attempt_update(context, %{"status" => :posted})
  end

  step "I attempt to post the archived transaction", context do
    attempt_update(context, %{"status" => :posted})
  end

  # The worker stores the update command before it finds no create
  # command under the other source, so the result carries the command
  # whose queue item a later step judges.
  step "I attempt to post the pending transaction from a different source", context do
    params =
      context
      |> update_params(%{"status" => :posted})
      |> Map.put("source", "another-source")

    assert {:error, %Command{} = command} = CommandApi.process_from_params(params)
    Map.put(context, :update_command, command)
  end

  step "I attempt to update the pending transaction with entries:", context do
    attempt_update(context, %{"status" => :pending, "entries" => entries(context)})
  end

  step "I attempt to post the pending transaction with entries:", context do
    attempt_update(context, %{"status" => :posted, "entries" => entries(context)})
  end

  step "I attempt to update the pending transaction with update idempotency key {string} with entries:",
       %{args: [update_idempk]} = context do
    payload = %{"status" => :pending, "entries" => entries(context)}
    attempt_update(context, payload, update_idempk)
  end

  step "the transaction is rejected with an error containing {string}",
       %{args: [text]} = context do
    assert_rejected(context.transaction_result, text)
    context
  end

  step "the update is rejected", context do
    assert {:error, %Ecto.Changeset{}} = context.transaction_update_result
    context
  end

  step "the update is rejected with an error containing {string}",
       %{args: [text]} = context do
    assert_rejected(context.transaction_update_result, text)
    context
  end

  step "exactly one of the transactions is accepted", context do
    assert [_accepted] = Enum.filter(context.concurrent_results, &match?({:ok, _, _}, &1))
    context
  end

  step "the other transaction is rejected with an error containing {string}",
       %{args: [text]} = context do
    assert [rejected] = Enum.reject(context.concurrent_results, &match?({:ok, _, _}, &1))
    assert_rejected(rejected, text)
    context
  end

  defp create_params(context, status) do
    key = %{"source" => @source, "source_idempk" => Ecto.UUID.generate()}

    params =
      Map.merge(key, %{
        "action" => "create_transaction",
        "instance_address" => context.instance.address,
        "payload" => %{"status" => status, "entries" => entries(context)}
      })

    {key, params}
  end

  # An update without a named update idempotency key gets a fresh one,
  # so it never collides with an earlier update. Public for
  # `ConcurrencyControlSteps`, whose clients post through the same params.
  @doc false
  def update_params(context, payload, update_idempk \\ Ecto.UUID.generate()) do
    Map.merge(context.transaction_key, %{
      "action" => "update_transaction",
      "instance_address" => context.instance.address,
      "update_idempk" => update_idempk,
      "payload" => payload
    })
  end

  defp update!(context, payload, update_idempk \\ Ecto.UUID.generate()) do
    assert {:ok, _transaction, command} =
             CommandApi.process_from_params(update_params(context, payload, update_idempk))

    Map.put(context, :command, command)
  end

  defp attempt_update(context, payload, update_idempk \\ Ecto.UUID.generate()) do
    result = CommandApi.process_from_params(update_params(context, payload, update_idempk))
    Map.put(context, :transaction_update_result, result)
  end

  defp entries(context) do
    Enum.map(context.datatable.maps, fn row ->
      %{
        "account_address" => row["account"],
        "amount" => String.to_integer(row["amount"]),
        "currency" => row["currency"]
      }
    end)
  end

  # The errors nest by payload, entry and field; matching on their
  # inspected form finds the message at any depth without walking it.
  # Field names are atoms and print unquoted, so requiring the text
  # inside a quoted string matches messages only, never a key such as
  # `negative_limit`.
  defp assert_rejected(result, text) do
    assert {:error, %Ecto.Changeset{} = changeset} = result
    errors = Ecto.Changeset.traverse_errors(changeset, fn {message, _opts} -> message end)

    assert inspect(errors) =~ ~r/"[^"]*#{Regex.escape(text)}[^"]*"/,
           "expected an error containing #{inspect(text)}, got: #{inspect(errors)}"
  end
end
