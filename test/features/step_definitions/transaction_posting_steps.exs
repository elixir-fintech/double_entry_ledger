defmodule DoubleEntryLedger.Features.StepDefinitions.TransactionPostingSteps do
  @moduledoc """
  Step definitions for transaction_posting.feature, plus the shared
  instance, transaction and balance steps that other features reuse
  (`a ledger instance`, `a second ledger instance`, their addressed
  variants, the posted balance checks).

  `:instance` is always the most recently created instance, the one
  account and transaction steps act on.

  Instances come from `InstanceStore.create/1`, accounts from the
  steps in `AccountSetupSteps`, and transactions from
  `CommandApi.process_from_params/2`, so every scenario exercises the
  full command pipeline end to end. Balance assertions re-read the
  accounts through `AccountStore.get_by_address/2` instead of trusting
  structs captured at creation time.

  A created transaction's source and idempotency key are kept as
  `:transaction_key` and its command as `:command`, the same keys the
  entry-table steps in `AvailableBalancesSteps` set, so "the pending
  transaction" steps work after either way of creating one. The
  `I create a ... transaction of ...` step also collects its commands,
  in creation order, as `:transaction_commands`, and keeps the params
  of the latest as `:transaction_params`.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias DoubleEntryLedger.Apis.CommandApi
  alias DoubleEntryLedger.Stores.{AccountStore, InstanceStore}

  step "a ledger instance", context do
    {:ok, instance} = InstanceStore.create(%{address: "cucumber:ledger"})

    Map.put(context, :instance, instance)
  end

  # The first instance stays reachable as `:first_instance`; account
  # steps that follow create their accounts in the second one.
  step "a second ledger instance", context do
    {:ok, instance} = InstanceStore.create(%{address: "cucumber:other"})

    context
    |> Map.put(:first_instance, context.instance)
    |> Map.put(:instance, instance)
  end

  step "a ledger instance {string}", %{args: [address]} = context do
    {:ok, instance} = InstanceStore.create(%{address: address})

    Map.put(context, :instance, instance)
  end

  step "a second ledger instance {string}", %{args: [address]} = context do
    {:ok, instance} = InstanceStore.create(%{address: address})

    context
    |> Map.put(:first_instance, context.instance)
    |> Map.put(:instance, instance)
  end

  step "I create a {word} transaction of {int} {word} between {string} and {string}",
       %{args: [status, amount, currency, from, to]} = context do
    {key, params} = create_params(context, status, amount, currency, from, to)
    {:ok, _transaction, command} = CommandApi.process_from_params(params)

    context
    |> Map.put(:transaction_key, key)
    |> Map.put(:transaction_params, params)
    |> Map.put(:command, command)
    |> Map.update(:transaction_commands, [command], &(&1 ++ [command]))
  end

  # The table's key/value rows are the command's trace context, kept as
  # `:trace_context` for the telemetry steps to look for.
  step "I create a {word} transaction of {int} {word} between {string} and {string} with trace context:",
       %{args: [status, amount, currency, from, to]} = context do
    trace_context = Map.new(context.datatable.maps, &{&1["key"], &1["value"]})
    {key, params} = create_params(context, status, amount, currency, from, to)
    params = Map.put(params, "trace_context", trace_context)
    assert {:ok, _transaction, command} = CommandApi.process_from_params(params)

    context
    |> Map.put(:transaction_key, key)
    |> Map.put(:command, command)
    |> Map.put(:trace_context, trace_context)
  end

  # Filler transactions for listing scenarios: each moves a constant
  # amount in the currency of `from`, and leaves `:transaction_key` and
  # `:command` on the transaction created before them.
  step "I create {int} more {atom} transactions between {string} and {string}",
       %{args: [count, status, from, to]} = context do
    %{currency: currency} = AccountStore.get_by_address(context.instance.address, from)

    for _ <- 1..count do
      {_key, params} = create_params(context, status, 100, to_string(currency), from, to)
      {:ok, _transaction, _command} = CommandApi.process_from_params(params)
    end

    context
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

  step "the posted balance of {string} in the first ledger instance is {int}",
       %{args: [address, expected]} = context do
    assert_posted_balance(context.first_instance.address, address, expected)
    context
  end

  step "the posted balance of {string} in instance {string} is {int}",
       %{args: [address, instance_address, expected]} = context do
    assert_posted_balance(instance_address, address, expected)
    context
  end

  defp assert_posted_balance(instance_address, address, expected) do
    account = AccountStore.get_by_address(instance_address, address)
    assert account != nil, "no account #{inspect(address)} in #{inspect(instance_address)}"
    assert account.posted.amount == expected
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
