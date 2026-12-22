defmodule DoubleEntryLedger.Features.StepDefinitions.EventSourcingSteps do
  @moduledoc """
  Step definitions for event_sourcing.feature's journal-event, balance
  history and stored-command assertions. Its listing steps live in
  `LedgerListingSteps`, its transaction and queue steps in the shared
  step modules.

  Every assertion re-reads the records from the database. "The latest
  journal event" is the first of the instance's journal events, which
  `JournalEventStore` lists newest first; "the latest balance history
  entry" likewise comes first in the account's balance history.
  "The transaction" is the instance's only transaction.

  The chain from a balance history row back to the API call is walked
  one link per step: the row's entry is kept as `:history_entry`, that
  entry's transaction as `:history_transaction`.

  `I note the latest journal event` keeps the event, read straight from
  its table, as `:noted_journal_event`; the unchanged check reads it
  again the same way and compares the whole struct, so a change to any
  of its columns fails the scenario.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import Ecto.Query, only: [from: 2]

  alias DoubleEntryLedger.{
    Account,
    Balance,
    BalanceHistoryEntry,
    Command,
    Entry,
    JournalEvent,
    Repo,
    Transaction
  }

  alias DoubleEntryLedger.Stores.{AccountStore, CommandStore, JournalEventStore}

  # Each event must be an account creation linked to no transaction, and
  # the accounts the events link to, paired with the address each event's
  # command created, must be exactly the instance's accounts.
  step "each journal event links to the account it created", context do
    instance_id = context.instance.id
    events = Repo.all(from(j in JournalEvent, where: j.instance_id == ^instance_id))
    assert [_ | _] = events, "the ledger instance has no journal events"

    assert Enum.map(events, & &1.command_map.action) ==
             Enum.map(events, fn _ -> :create_account end)

    assert Enum.map(events, & &1.transaction_id) == Enum.map(events, fn _ -> nil end)

    linked = Enum.map(events, &{&1.account_id, &1.command_map.payload.address})

    accounts =
      Repo.all(
        from(a in Account, where: a.instance_id == ^instance_id, select: {a.id, a.address})
      )

    assert Enum.sort(linked) == Enum.sort(accounts)
    context
  end

  step "the latest journal event links the command to its transaction", context do
    command_id = context.command.id
    %Transaction{id: transaction_id} = only_transaction!(context)

    assert %JournalEvent{
             command_id: ^command_id,
             transaction_id: ^transaction_id,
             account_id: nil
           } = latest_journal_event!(context)

    context
  end

  # The latest event must be the one the last command wrote, so a later
  # write to any other event cannot go unnoticed by the comparison.
  step "I note the latest journal event", context do
    command_id = context.command.id
    assert %JournalEvent{id: id, command_id: ^command_id} = latest_journal_event!(context)
    Map.put(context, :noted_journal_event, Repo.get!(JournalEvent, id))
  end

  step "the noted journal event is unchanged", context do
    noted = context.noted_journal_event
    assert Repo.get!(JournalEvent, noted.id) == noted
    context
  end

  # The event's command map must equal the one stored with the command
  # it links to, the command the scenario's last step submitted.
  step "the latest journal event carries the command's original payload", context do
    command_id = context.command.id
    assert %Command{command_map: command_map} = CommandStore.get_by_id(command_id)

    assert %JournalEvent{command_id: ^command_id, command_map: ^command_map} =
             latest_journal_event!(context)

    context
  end

  step "the account {string} has {int} balance history entry/entries",
       %{args: [address, expected]} = context do
    %Account{id: account_id} = account!(context, address)
    query = from(b in BalanceHistoryEntry, where: b.account_id == ^account_id)
    assert Repo.aggregate(query, :count) == expected
    context
  end

  step "the latest balance history entry of {string} links to the transaction's entry",
       %{args: [address]} = context do
    %Account{id: account_id} = account!(context, address)
    %Transaction{id: transaction_id} = only_transaction!(context)

    {:ok, {[latest | _], _meta}} =
      AccountStore.list_balance_history_by_address(context.instance.address, address)

    assert %BalanceHistoryEntry{account_id: ^account_id, entry_id: entry_id} = latest

    transaction_entries =
      Repo.all(
        from(e in Entry,
          where: e.transaction_id == ^transaction_id and e.account_id == ^account_id,
          select: e.id
        )
      )

    assert [^entry_id] = transaction_entries
    Map.put(context, :history_entry, Repo.get!(Entry, entry_id))
  end

  # A row snapshots the account's pending `Balance` after the change; its
  # `debit` is the cumulative pending debit, which an update of a hold
  # replaces with the new amount.
  step "the latest balance history entry of {string} shows a pending debit of {int}",
       %{args: [address, expected]} = context do
    %Account{id: account_id} = account!(context, address)

    {:ok, {[latest | _], _meta}} =
      AccountStore.list_balance_history_by_address(context.instance.address, address)

    assert %BalanceHistoryEntry{account_id: ^account_id, pending: %Balance{debit: ^expected}} =
             latest

    context
  end

  step "that entry links to the transaction", context do
    transaction = only_transaction!(context)
    assert context.history_entry.transaction_id == transaction.id
    Map.put(context, :history_transaction, transaction)
  end

  # The transaction's one journal event must name the command the
  # scenario submitted, and that command must be stored.
  step "that transaction links to its journal event and command", context do
    transaction_id = context.history_transaction.id
    command_id = context.command.id

    assert [%JournalEvent{command_id: ^command_id}] =
             Repo.all(from(j in JournalEvent, where: j.transaction_id == ^transaction_id))

    assert %Command{id: ^command_id} = CommandStore.get_by_id(command_id)
    context
  end

  # The stored command must have been processed, or an unchanged payload
  # would prove nothing; its command map (action, source, idempotency
  # keys and payload), trace context and instance must then equal those
  # of the command as it was stored when it was enqueued.
  step "the command's payload is unchanged from what was submitted", context do
    submitted = context.command
    stored = CommandStore.get_by_id(submitted.id)

    assert stored.command_queue_item.status == :processed
    assert stored.command_map == submitted.command_map
    assert stored.trace_context == submitted.trace_context
    assert stored.instance_id == submitted.instance_id
    context
  end

  defp latest_journal_event!(context) do
    {:ok, {[latest | _], _meta}} = JournalEventStore.list_for_instance(context.instance)
    latest
  end

  defp only_transaction!(context) do
    instance_id = context.instance.id
    assert [transaction] = Repo.all(from(t in Transaction, where: t.instance_id == ^instance_id))
    transaction
  end

  defp account!(context, address) do
    account = AccountStore.get_by_address(context.instance.address, address)
    assert account != nil, "no account named #{inspect(address)}"
    account
  end
end
