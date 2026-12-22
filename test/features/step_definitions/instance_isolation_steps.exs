defmodule DoubleEntryLedger.Features.StepDefinitions.InstanceIsolationSteps do
  @moduledoc """
  Step definitions for instance_isolation.feature's address-scoped
  lookups. The instances come from the addressed instance steps in
  `TransactionPostingSteps`, the listings from `LedgerListingSteps`.

  Every lookup goes through a store function that takes an instance
  address, so a record must be found through its own instance and not
  through another. Single-record lookups keep their result, possibly
  `nil`, as `:fetched` for a later `Then` to judge. Accounts confirmed
  to exist are collected in `:found_accounts` so they can be compared.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias DoubleEntryLedger.{Account, Command}

  alias DoubleEntryLedger.Stores.{
    AccountStore,
    CommandStore,
    InstanceStore,
    JournalEventStore
  }

  step "the account {string} exists in instance {string}",
       %{args: [address, instance_address]} = context do
    account = AccountStore.get_by_address(instance_address, address)
    assert %Account{} = account, "no account #{inspect(address)} in #{inspect(instance_address)}"

    Map.update(context, :found_accounts, [account], &(&1 ++ [account]))
  end

  step "the instances' accounts are distinct records", context do
    assert [first, second] = context.found_accounts
    assert first.id != second.id
    assert first.instance_id != second.instance_id
    context
  end

  step "I look up the account {string} in instance {string}",
       %{args: [address, instance_address]} = context do
    Map.put(context, :fetched, AccountStore.get_by_address(instance_address, address))
  end

  step "I find an account belonging to {string}", %{args: [instance_address]} = context do
    assert %Account{instance_id: instance_id} = context.fetched
    assert instance_id == instance!(instance_address).id
    context
  end

  step "I fetch that command by id through instance {string}",
       %{args: [instance_address]} = context do
    command = CommandStore.get_by_instance_address_and_id(instance_address, context.command.id)
    Map.put(context, :fetched, command)
  end

  # "Latest" is the first event of the instance's listing, which is
  # ordered newest first.
  step "I fetch the latest journal event of {string} by id through instance {string}",
       %{args: [owner_address, instance_address]} = context do
    {:ok, {[latest | _], _meta}} =
      JournalEventStore.list_for_instance(instance!(owner_address))

    event = JournalEventStore.get_by_instance_address_and_id(instance_address, latest.id)
    Map.put(context, :fetched, event)
  end

  step "nothing is found", context do
    assert context.fetched == nil
    context
  end

  step "the command is found", context do
    command_id = context.command.id
    assert %Command{id: ^command_id} = context.fetched
    context
  end

  defp instance!(address) do
    instance = InstanceStore.get_by_address(address)
    assert instance != nil, "no ledger instance #{inspect(address)}"
    instance
  end
end
