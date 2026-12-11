defmodule DoubleEntryLedger.Features.StepDefinitions.LedgerListingSteps do
  @moduledoc """
  Listing steps for instance_isolation.feature, ledger_queries.feature
  and event_sourcing.feature.

  Each `I list ...` step reads one page through the store's listing
  function and keeps its records as `:listing`, a plain list; the
  assertions judge `:listing` alone. An instance address that does not
  exist lists nothing rather than failing.

  The `... of the ledger instance` transaction listings also keep the
  page's `%Flop.Meta{}` as `:listing_meta` and the query itself as
  `:list_fun`, a function of the Flop params, so "the next page" re-runs
  the same query from the page's end cursor. A listing whose params
  Flop refuses keeps the whole result as `:listing_result` instead.
  The per-account transaction listing keeps the transaction of each
  `{transaction, account, entry, balance_history_entry}` row.

  Every record kind has its own count step instead of one generic
  `{int} {word}` pattern, so a count step reads only the records it
  names and an unknown kind is an undefined step, not a silent match.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import Ecto.Query, only: [from: 2]

  alias DoubleEntryLedger.{Account, Repo, Transaction}

  alias DoubleEntryLedger.Stores.{
    AccountStore,
    CommandStore,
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

  step "I list the transactions of the ledger instance", context do
    list_transactions(context, %{})
  end

  step "I list the transactions of the ledger instance filtered by status {atom}",
       %{args: [status]} = context do
    list_transactions(context, %{filters: [%{field: :status, op: :==, value: status}]})
  end

  step "I list the first {int} transactions of the ledger instance",
       %{args: [first]} = context do
    list_transactions(context, %{first: first})
  end

  # `:inserted_at` is sortable but not in `Transaction`'s filterable list.
  step "I list the transactions of the ledger instance filtered by an unsupported field",
       context do
    filters = [%{field: :inserted_at, op: :<=, value: DateTime.utc_now()}]
    result = TransactionStore.list_for_instance(context.instance, %{filters: filters})
    Map.put(context, :listing_result, result)
  end

  step "I list the transactions touching the account {string}", %{args: [address]} = context do
    {:ok, {rows, _meta}} =
      TransactionStore.list_for_instance_and_account_address(context.instance.address, address)

    Map.put(context, :listing, Enum.map(rows, &elem(&1, 0)))
  end

  step "I list the accounts of the ledger instance filtered by type {atom}",
       %{args: [type]} = context do
    params = %{filters: [%{field: :type, op: :==, value: type}]}
    {:ok, {accounts, _meta}} = AccountStore.list_for_instance(context.instance, params)
    Map.put(context, :listing, accounts)
  end

  step "I list the balance history of {string}", %{args: [address]} = context do
    {:ok, {entries, _meta}} =
      AccountStore.list_balance_history_by_address(context.instance.address, address)

    Map.put(context, :listing, entries)
  end

  step "I list the journal events of the account {string}", %{args: [address]} = context do
    {:ok, {events, _meta}} =
      JournalEventStore.list_for_account_address(context.instance.address, address)

    Map.put(context, :listing, events)
  end

  step "I list the ledger instance's journal events", context do
    Map.put(context, :listing, journal_events(context.instance))
  end

  step "I list the commands of the ledger instance", context do
    {:ok, {commands, _meta}} = CommandStore.list_for_instance(context.instance)
    Map.put(context, :listing, commands)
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

  step "the listing holds {int} balance history entry/entries", %{args: [expected]} = context do
    assert length(context.listing) == expected
    context
  end

  step "the listing holds {int} command(s)", %{args: [expected]} = context do
    assert length(context.listing) == expected
    context
  end

  # Cursor pagination: the next page starts after the current page's end
  # cursor and keeps the query's default page size.
  step "the next page holds {int} transaction(s)", %{args: [expected]} = context do
    {:ok, {transactions, _meta}} = context.list_fun.(%{after: context.listing_meta.end_cursor})
    assert length(transactions) == expected
    context
  end

  step "the first transaction in the listing is the pending transaction", context do
    %{transaction: %Transaction{id: pending_id}} = CommandStore.get_by_id(context.command.id)
    assert [%Transaction{id: ^pending_id} | _] = context.listing
    context
  end

  step "the transaction in the listing is {atom}", %{args: [status]} = context do
    assert [%Transaction{status: ^status}] = context.listing
    context
  end

  step "the account in the listing is {string}", %{args: [address]} = context do
    assert [%Account{address: ^address}] = context.listing
    context
  end

  step "the entries are ordered newest first", context do
    assert_newest_first(context.listing, "entries")
    context
  end

  step "the events are ordered newest first", context do
    assert_newest_first(context.listing, "events")
    context
  end

  # "The transaction events" are those of the commands the scenario's
  # `I create a ... transaction of ...` steps collected, in creation
  # order; the listing must open with them, the latest first.
  step "the first events are the transaction events, latest transaction first", context do
    expected = context.transaction_commands |> Enum.map(& &1.id) |> Enum.reverse()
    {events, _rest} = Enum.split(context.listing, length(expected))

    assert Enum.map(events, & &1.command_id) == expected

    assert Enum.map(events, & &1.command_map.action) ==
             Enum.map(expected, fn _ -> :create_transaction end)

    refute nil in Enum.map(events, & &1.transaction_id)
    context
  end

  # The listing must close with one account-creation event per account
  # of the instance, and hold no other account creation before them.
  step "the account creations come last", context do
    account_ids =
      Repo.all(from(a in Account, where: a.instance_id == ^context.instance.id, select: a.id))

    assert [_ | _] = account_ids, "the ledger instance has no accounts"
    {earlier, last} = Enum.split(context.listing, -length(account_ids))

    assert Enum.map(last, & &1.command_map.action) ==
             Enum.map(account_ids, fn _ -> :create_account end)

    assert Enum.sort(Enum.map(last, & &1.account_id)) == Enum.sort(account_ids)
    refute :create_account in Enum.map(earlier, & &1.command_map.action)
    context
  end

  # A filter on a field outside the schema's filterable list fails Flop's
  # validation: the error carries the meta with the `:filters` errors.
  step "the query is rejected", context do
    assert {:error, %Flop.Meta{errors: [filters: [_ | _]]}} = context.listing_result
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

  defp assert_newest_first(listing, kind) do
    inserted = Enum.map(listing, & &1.inserted_at)
    assert inserted == Enum.sort(inserted, {:desc, DateTime})
    assert inserted == Enum.uniq(inserted), "#{kind} share an insertion time"
  end

  defp list_transactions(context, params) do
    instance = context.instance
    list_fun = &TransactionStore.list_for_instance(instance, &1)
    {:ok, {transactions, meta}} = list_fun.(params)

    context
    |> Map.put(:list_fun, list_fun)
    |> Map.put(:listing_meta, meta)
    |> Map.put(:listing, transactions)
  end

  # `JournalEventStore` lists by instance, not by address, so an unknown
  # address has no instance to list for.
  defp journal_events(nil), do: []

  defp journal_events(instance) do
    {:ok, {events, _meta}} = JournalEventStore.list_for_instance(instance)
    events
  end
end
