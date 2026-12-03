defmodule DoubleEntryLedger.Features.StepDefinitions.TransactionPostingSteps do
  @moduledoc """
  Step definitions for transaction_posting.feature.

  Instances come from `InstanceStore.create/1`, accounts from the
  steps in `AccountSetupSteps`, and transactions from
  `CommandApi.process_from_params/2`, so every scenario exercises the
  full command pipeline end to end. Balance assertions re-read the
  accounts through `AccountStore.get_by_address/2` instead of trusting
  structs captured at creation time.

  A created transaction's source and idempotency key are kept as
  `:transaction_key` and its command as `:command`, the same keys the
  entry-table steps in `AvailableBalancesSteps` set, so "the pending
  transaction" steps work after either way of creating one.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias DoubleEntryLedger.Apis.CommandApi
  alias DoubleEntryLedger.Stores.{AccountStore, InstanceStore}

  step "a ledger instance", context do
    {:ok, instance} = InstanceStore.create(%{address: "cucumber:ledger"})

    Map.put(context, :instance, instance)
  end

  step "I create a {word} transaction of {int} {word} between {string} and {string}",
       %{args: [status, amount, currency, from, to]} = context do
    {key, params} = create_params(context, status, amount, currency, from, to)
    {:ok, _transaction, command} = CommandApi.process_from_params(params)

    context
    |> Map.put(:transaction_key, key)
    |> Map.put(:command, command)
  end

  step "I attempt to create a(n) {atom} transaction of {int} {word} between {string} and {string}",
       %{args: [status, amount, currency, from, to]} = context do
    {_key, params} = create_params(context, status, amount, currency, from, to)
    Map.put(context, :transaction_result, CommandApi.process_from_params(params))
  end

  # `:available` is a plain integer; `:posted` and `:pending` are
  # %Balance{} structs whose amount is the direction-aware total.
  step "the {word} balance of {string} is {int}",
       %{args: [kind, address, expected]} = context do
    account = AccountStore.get_by_address(context.instance.address, address)
    assert account != nil, "no account named #{inspect(address)}"

    actual =
      case String.to_existing_atom(kind) do
        :available -> account.available
        balance -> Map.fetch!(account, balance).amount
      end

    assert actual == expected
    context
  end

  defp create_params(context, status, amount, currency, from, to) do
    key = %{"source" => "cucumber", "source_idempk" => Ecto.UUID.generate()}

    params =
      Map.merge(key, %{
        "action" => "create_transaction",
        "instance_address" => context.instance.address,
        "payload" => %{
          "status" => status,
          "entries" => [
            %{"account_address" => from, "amount" => amount, "currency" => currency},
            %{"account_address" => to, "amount" => amount, "currency" => currency}
          ]
        }
      })

    {key, params}
  end
end
