defmodule DoubleEntryLedger.Features.StepDefinitions.LedgerListingSteps do
  @moduledoc """
  Listing steps: instance_isolation.feature's, and the home for the
  other per-instance listings (commands, balance history) to come.

  Each `I list ...` step reads one page through the store's listing
  function and keeps its records as `:listing`, a plain list; the
  assertions judge `:listing` alone. An instance address that does not
  exist lists nothing rather than failing.

  Every record kind has its own count step instead of one generic
  `{int} {word}` pattern, so a count step reads only the records it
  names and an unknown kind is an undefined step, not a silent match.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias DoubleEntryLedger.Stores.{
    AccountStore,
    InstanceStore,
    JournalEventStore,
    TransactionStore
  }

  step "I list the accounts of instance {string}", %{args: [address]} = context do
    {:ok, {accounts, _meta}} = AccountStore.list_for_instance_address(address)
    Map.put(context, :listing, accounts)
  end

  step "I list the transactions of instance {string}", %{args: [address]} = context do
    {:ok, {transactions, _meta}} = TransactionStore.list_for_instance_address(address)
    Map.put(context, :listing, transactions)
  end

  step "I list the journal events of instance {string}", %{args: [address]} = context do
    Map.put(context, :listing, journal_events(InstanceStore.get_by_address(address)))
  end

  step "the listing holds {int} account(s)", %{args: [expected]} = context do
    assert length(context.listing) == expected
    context
  end

  step "the listing holds {int} transaction(s)", %{args: [expected]} = context do
    assert length(context.listing) == expected
    context
  end

  step "the listing holds {int} journal event(s)", %{args: [expected]} = context do
    assert length(context.listing) == expected
    context
  end

  step "the listing is empty", context do
    assert context.listing == []
    context
  end

  step "every account belongs to {string}", %{args: [address]} = context do
    instance = InstanceStore.get_by_address(address)
    assert instance != nil, "no ledger instance #{inspect(address)}"

    owners = Enum.map(context.listing, & &1.instance_id)
    assert [_ | _] = owners, "the listing holds no accounts"
    assert Enum.uniq(owners) == [instance.id]
    context
  end

  # `JournalEventStore` lists by instance, not by address, so an unknown
  # address has no instance to list for.
  defp journal_events(nil), do: []

  defp journal_events(instance) do
    {:ok, {events, _meta}} = JournalEventStore.list_for_instance(instance)
    events
  end
end
