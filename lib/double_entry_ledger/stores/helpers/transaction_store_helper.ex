defmodule DoubleEntryLedger.Stores.TransactionStoreHelper do
  @moduledoc """
  Provides helper functions for building Ecto.Multi operations related to transactions
  in the double-entry ledger system.

  This module focuses on constructing changesets and multi-step operations for creating
  and updating transactions, ensuring that all necessary validations and business rules
  are applied.
  ## Key Functionality
  * **Transaction Creation**: Build Ecto.Multi operations for creating new transactions
  * **Transaction Updates**: Build Ecto.Multi operations for updating existing transactions
  * **Concurrency**: Lock the accounts' rows in id order before writing them
    (`lock_accounts/1`), so concurrent writers on shared accounts wait for each
    other instead of deadlocking; a version check that still fails raises
    `Ecto.StaleEntryError`, which the builders turn into a step failure
  * **Status Transitions**: Handle transaction status changes with appropriate validations
  ## Usage Examples
  """

  import Ecto.Query, only: [from: 2, dynamic: 2]

  alias Ecto.Multi

  alias DoubleEntryLedger.{
    Account,
    BalanceHistoryEntry,
    Entry,
    PendingTransactionLookup,
    Transaction,
    Types
  }

  alias DoubleEntryLedger.Repo.Proxy, as: Repo

  @schema_prefix DoubleEntryLedger.Config.schema_prefix()

  @doc """
  Builds an `Ecto.Multi` to create a new transaction. This is used as a building block for more complex
  operations.

  It locks the accounts of the transaction's entries (`lock_accounts/1`) before the entries read
  them, so the balances it writes are the latest committed ones. The accounts' `lock_version`
  check stays as a backstop against a writer that changes an account without taking that lock:
  its `Ecto.StaleEntryError` is returned as an error tuple, which becomes an
  `Ecto.Multi.failure()` for the caller to handle.

  ## Parameters

    - `multi` - The existing `Ecto.Multi` struct.
    - `step` - An atom representing the name of the operation.
    - `transaction` - A map of transaction attributes.
    - `repo` - The repository module (defaults to `Repo`).

  ## Returns

    - An `Ecto.Multi` struct with the create operation added.
  """
  @spec build_create(Multi.t(), atom(), map(), Ecto.Repo.t()) :: Multi.t()
  # Dialyzer requires a map here
  def build_create(multi, step, %{} = transaction, repo \\ Repo) do
    multi
    |> Multi.run(step, fn _, _ ->
      try do
        # Before the changeset: its entries read their accounts, and the
        # cascade below updates them in payload order.
        lock_accounts(entry_account_ids(transaction))

        Transaction.changeset(%Transaction{}, transaction)
        |> repo.insert()
      rescue
        e in Ecto.StaleEntryError ->
          {:error, e}
      end
    end)
    |> insert_balance_history_entries({step, :balance_history_entries}, step, repo)
  end

  @doc """
  Parallel build path that bypasses `cast_assoc(:entries)` and
  inserts entries via `Repo.insert_all/3`, updating accounts with
  explicit `lock_version`-checked UPDATEs.

  Behaviour-equivalent to `build_create/4` for the
  `:create_transaction` action: same validations (balanced per
  currency, ≥2 entries, accounts on same ledger) and same concurrency
  handling. Its read of the accounts takes their row locks in id order,
  as `lock_accounts/1` does, and the `lock_version` check stays as a
  backstop (raises `Ecto.StaleEntryError` on a mismatch — the OCC retry
  handler in `OCC.Processor.retry/5` matches it under step `:transaction`).

  Used by the `insert_all` config branch of
  `CreateTransactionCommand.build_transaction/4`. Only `:posted` and
  `:pending` statuses are supported here (the update path —
  `pending_to_*` transitions — still flows through `build_create/4`).
  """
  @spec build_create_insert_all(Multi.t(), atom(), map(), Ecto.Repo.t()) :: Multi.t()
  def build_create_insert_all(multi, step, %{} = transaction_map, repo \\ Repo) do
    multi
    |> Multi.run(step, fn _, _ ->
      try do
        do_create_insert_all(transaction_map, repo)
      rescue
        e in Ecto.StaleEntryError ->
          {:error, e}
      end
    end)
    |> insert_balance_history_entries({step, :balance_history_entries}, step, repo)
  end

  defp do_create_insert_all(
         %{entries: entries, instance_id: instance_id, status: status} = transaction_map,
         repo
       ) do
    account_ids = Enum.map(entries, & &1.account_id)

    # The read takes the accounts' row locks in id order, as
    # `lock_accounts/1` does, so the balances it returns stay current.
    accounts =
      repo.all(
        from(a in Account,
          prefix: ^@schema_prefix,
          where: a.id in ^account_ids,
          order_by: a.id,
          lock: "FOR NO KEY UPDATE"
        )
      )

    accounts_by_id = Map.new(accounts, &{&1.id, &1})

    with :ok <- assert_min_entries(transaction_map, entries),
         :ok <- assert_accounts_on_ledger(transaction_map, accounts_by_id, entries, instance_id),
         :ok <- assert_balanced(transaction_map, entries),
         {:ok, account_updates} <-
           compute_account_updates(transaction_map, accounts_by_id, entries, status) do
      now = DateTime.utc_now()

      with {:ok, transaction} <-
             Transaction.parent_changeset(%Transaction{}, transaction_map) |> repo.insert() do
        entry_rows = insert_entries(transaction, entries, now, repo)
        update_accounts!(account_updates, accounts_by_id, now, repo)

        # Skip the round-trip preload: we already have the entries (we
        # built and inserted them) and the post-update account state
        # (we computed it). Build the Entry/Account structs locally so
        # the downstream BHE step gets `entry.account` populated
        # without two extra SELECTs per command.
        transaction_with_entries =
          attach_entries_locally(transaction, entry_rows, account_updates, accounts_by_id, now)

        {:ok, transaction_with_entries}
      end
    end
  end

  defp insert_entries(transaction, entries, now, repo) do
    rows =
      Enum.map(entries, fn entry ->
        %{
          id: Ecto.UUID.generate(),
          transaction_id: transaction.id,
          account_id: entry.account_id,
          type: entry.type,
          value: entry.value,
          inserted_at: now,
          updated_at: now
        }
      end)

    {_count, _} = repo.insert_all(Entry, rows, prefix: @schema_prefix)
    rows
  end

  defp attach_entries_locally(transaction, entry_rows, account_updates, accounts_by_id, now) do
    updated_accounts =
      Map.new(account_updates, fn {id, update} ->
        base = Map.fetch!(accounts_by_id, id)

        updated = %{
          base
          | posted: update.posted,
            pending: update.pending,
            available: update.available,
            lock_version: update.lock_version,
            updated_at: now
        }

        {id, updated}
      end)

    entries =
      Enum.map(entry_rows, fn row ->
        account = Map.fetch!(updated_accounts, row.account_id)
        struct(Entry, Map.put(row, :account, account))
      end)

    %{transaction | entries: entries}
  end

  @doc """
  Takes the row locks of the accounts `account_ids` in id order, inside the
  caller's transaction, and returns their ids.

  The lock is `FOR NO KEY UPDATE`, the one an UPDATE of the row takes anyway,
  so it blocks other account writers but not inserts that only reference the
  account (entries, balance history). PostgreSQL applies `ORDER BY` before the
  locking clause, so the rows are locked in id order.

  Every writer that changes several accounts takes their locks this way
  before its first account write. Two writers that share accounts then lock
  them in the same order and cannot deadlock; locking in payload order,
  preload order or a query plan's row order can form a cycle, which
  PostgreSQL breaks by aborting one writer with `40P01 deadlock_detected`.
  A writer that reads the accounts after this lock also sees their latest
  committed balances, so its version-checked UPDATE does not go stale.

  It runs through the configured repo (`Repo.Proxy`), as the builders' other
  reads do (`Repo.preload/3`, the entries' `Repo.get/2`), on the caller's
  connection inside its transaction. The builders' `repo` argument stays the
  write path, which is where tests inject failures.
  """
  @spec lock_accounts([Ecto.UUID.t()]) :: [Ecto.UUID.t()]
  def lock_accounts(account_ids) do
    ids = Enum.uniq(account_ids)
    lock_accounts_where(dynamic([a], a.id in ^ids))
  end

  # The accounts of a stored transaction's entries, locked as in
  # `lock_accounts/1`.
  defp lock_transaction_accounts(transaction_id) do
    entry_accounts =
      from(e in Entry,
        prefix: ^@schema_prefix,
        where: e.transaction_id == ^transaction_id,
        select: e.account_id
      )

    lock_accounts_where(dynamic([a], a.id in subquery(entry_accounts)))
  end

  defp current_status(transaction_id) do
    Repo.one!(
      from(t in Transaction,
        prefix: ^@schema_prefix,
        where: t.id == ^transaction_id,
        select: t.status
      )
    )
  end

  defp lock_accounts_where(condition) do
    Repo.all(
      from(a in Account,
        prefix: ^@schema_prefix,
        where: ^condition,
        order_by: a.id,
        lock: "FOR NO KEY UPDATE",
        select: a.id
      )
    )
  end

  defp entry_account_ids(%{entries: entries}) when is_list(entries),
    do: entries |> Enum.map(&Map.get(&1, :account_id)) |> Enum.reject(&is_nil/1)

  defp entry_account_ids(_transaction), do: []

  # Issues one UPDATE per unique account, scoped by lock_version. A
  # row-count mismatch is mapped to Ecto.StaleEntryError so that the
  # OCC retry handler catches it the same way as the legacy path.
  defp update_accounts!(account_updates, accounts_by_id, now, repo) do
    Enum.each(account_updates, fn {account_id, update} ->
      old_lv = update.lock_version - 1

      query =
        from(a in Account,
          prefix: ^@schema_prefix,
          where: a.id == ^account_id and a.lock_version == ^old_lv
        )

      {count, _} =
        repo.update_all(query,
          set: [
            posted: update.posted,
            pending: update.pending,
            available: update.available,
            lock_version: update.lock_version,
            updated_at: now
          ]
        )

      if count == 0 do
        account = Map.fetch!(accounts_by_id, account_id)
        raise Ecto.StaleEntryError, action: :update, changeset: Ecto.Changeset.change(account)
      end
    end)
  end

  defp compute_account_updates(transaction_map, accounts_by_id, entries, status) do
    Enum.reduce_while(entries, {:ok, %{}}, fn entry, {:ok, acc} ->
      case compute_account_update(accounts_by_id, entry, status) do
        {:ok, account_id, update} ->
          {:cont, {:ok, Map.put(acc, account_id, update)}}

        {:error, field, message} ->
          {:halt, {:error, validation_error_changeset(transaction_map, field, message)}}
      end
    end)
  end

  defp compute_account_update(accounts_by_id, entry, status) do
    case Map.fetch(accounts_by_id, entry.account_id) do
      {:ok, account} -> balance_change_update(account, entry, status)
      :error -> {:error, :account_id, "account not found"}
    end
  end

  defp balance_change_update(account, entry, status) do
    case Account.compute_balance_changes(account, entry, status) do
      {:ok, update} -> {:ok, account.id, update}
      {:error, _field, _message} = error -> error
    end
  end

  defp assert_min_entries(_transaction_map, entries) when length(entries) >= 2, do: :ok

  defp assert_min_entries(transaction_map, _entries),
    do:
      {:error,
       validation_error_changeset(transaction_map, :entry_count, "must have at least 2 entries")}

  defp assert_accounts_on_ledger(transaction_map, accounts_by_id, entries, instance_id) do
    if Enum.all?(entries, &account_on_ledger?(accounts_by_id, &1.account_id, instance_id)) do
      :ok
    else
      {:error,
       validation_error_changeset(transaction_map, :account_id, "accounts must be on same ledger")}
    end
  end

  defp account_on_ledger?(accounts_by_id, account_id, instance_id) do
    match?({:ok, %{instance_id: ^instance_id}}, Map.fetch(accounts_by_id, account_id))
  end

  defp assert_balanced(transaction_map, entries) do
    case Transaction.assert_balanced(entries) do
      :ok ->
        :ok

      {:error, :unbalanced} ->
        {:error,
         validation_error_changeset(transaction_map, :value, "must have equal debit and credit")}
    end
  end

  defp validation_error_changeset(transaction_map, field, message) do
    %Transaction{}
    |> Transaction.parent_changeset(transaction_map)
    |> Ecto.Changeset.add_error(field, message)
  end

  @doc """
  Builds an `Ecto.Multi` to update a transaction. This is used as a building block for more complex
  operations.

  It locks the accounts of the transaction's stored entries (`lock_accounts/1`) before reloading
  the entries and accounts, so the balances it writes are the latest committed ones.

  The transaction may have been posted or archived since the caller read it, so its status is read
  again under those locks, before any balance is checked. Every writer that posts or archives a
  transaction holds the locks of its accounts, so the status is current until this one is done.

  Two checks stay as a backstop against a writer that does not take the locks: the UPDATE only
  matches a transaction that is still pending, and the accounts' `lock_version` must not have moved.
  Either raises `Ecto.StaleEntryError` otherwise. The error is returned as an error tuple, which
  becomes an `Ecto.Multi.failure()` for the caller to handle; the OCC retry then reads the
  transaction again.

  A transaction that is already `:posted` or `:archived` is not updated: the step fails with the
  changeset of `Transaction.finalized_changeset/2`, which carries the status error.

  ## Parameters

    - `multi` - The existing `Ecto.Multi` struct.
    - `step` - An atom representing the name of the operation.
    - `transaction` - The `Transaction` struct to be updated.
    - `attrs` - A map of attributes for the update.
    - `repo` - The repository module (defaults to `Repo`).

  ## Returns

    - An `Ecto.Multi` struct with the update operation added.
  """
  @spec build_update(Multi.t(), atom(), Transaction.t() | atom(), map(), Ecto.Repo.t()) ::
          Multi.t()
  def build_update(multi, step, transaction_or_step, attrs, repo \\ Repo) do
    multi
    |> Multi.run(step, fn _, changes ->
      transaction =
        cond do
          is_struct(transaction_or_step, Transaction) -> transaction_or_step
          is_atom(transaction_or_step) -> Map.fetch!(changes, transaction_or_step)
        end

      # Before the preload: the cascade below updates the accounts in the
      # order the preload returns the entries.
      lock_transaction_accounts(transaction.id)

      # After the locks: a writer they waited for may have finalized the
      # transaction, and released its hold from the pending balances.
      transaction =
        %{transaction | status: current_status(transaction.id)}
        |> Repo.preload([entries: :account], force: true)

      try do
        transaction
        |> update_changeset(attrs)
        |> repo.update()
      rescue
        e in Ecto.StaleEntryError ->
          {:error, e}
      end
    end)
    |> insert_balance_history_entries({step, :balance_history_entries}, step, repo)
    |> delete_lookup_on_terminal({step, :delete_lookup}, step, repo)
  end

  # Deletes the `pending_transaction_lookup` row for the updated
  # transaction when its new status is terminal (`:posted` or
  # `:archived`). The lookup row is no longer needed once the tx
  # leaves `:pending`. Mirrors the batched writer's `deleted_lookups`
  # CTE so the two paths stay byte-equal.
  @spec delete_lookup_on_terminal(Multi.t(), term(), atom(), Ecto.Repo.t()) :: Multi.t()
  defp delete_lookup_on_terminal(multi, step_name, tx_step, repo) do
    Multi.run(multi, step_name, fn _repo, changes ->
      tx = Map.fetch!(changes, tx_step)

      if Transaction.terminal?(tx.status) do
        {count, _} =
          from(ptl in PendingTransactionLookup,
            prefix: ^@schema_prefix,
            where: ptl.transaction_id == ^tx.id
          )
          |> repo.delete_all()

        {:ok, count}
      else
        {:ok, 0}
      end
    end)
  end

  # Inserts one BalanceHistoryEntry per entry on the transaction at `tx_step`.
  # Reads the post-write `Account` struct from `entry.account` (populated by
  # `put_account_assoc/2` during the cascading insert/update). Bypasses
  # `cast_assoc`/`put_assoc` to use a single batched `Repo.insert_all/3`.
  @spec insert_balance_history_entries(Multi.t(), term(), atom(), Ecto.Repo.t()) :: Multi.t()
  defp insert_balance_history_entries(multi, bhe_step, tx_step, repo) do
    Multi.run(multi, bhe_step, fn _repo, changes ->
      transaction = Map.fetch!(changes, tx_step)
      now = DateTime.utc_now()

      bhe_attrs =
        Enum.map(transaction.entries, fn entry ->
          BalanceHistoryEntry.build_from_account(entry.account, entry, now)
        end)

      {count, _} = repo.insert_all(BalanceHistoryEntry, bhe_attrs, prefix: @schema_prefix)

      {:ok, count}
    end)
  end

  # A posted or archived transaction has no transition left: its changeset
  # only carries the status error, so the update fails as a validation error.
  #
  # A pending one is updated under a write-time guard, as in the batch
  # writer's `WHERE t.status = 'pending'`: the UPDATE only matches a
  # transaction that is still pending. One that another writer posted or
  # archived since it was read matches no row and raises
  # `Ecto.StaleEntryError`; the retry then reads it as final.
  #
  # `optimistic_lock/3` filters on the field's value, so it is built on the
  # struct, which is still `:pending`, and not on the changeset, which
  # already carries the new status. Its incrementer writes that new status.
  # For an edit that stays pending this is a same-value write, and it is
  # needed: Ecto skips the UPDATE of a row without field changes, and the
  # guard with it.
  @spec update_changeset(Transaction.t(), map()) :: Ecto.Changeset.t()
  defp update_changeset(%{status: :pending} = transaction, attrs) do
    changeset = Transaction.changeset(transaction, attrs, update_transition(transaction, attrs))
    new_status = Ecto.Changeset.get_field(changeset, :status)

    transaction
    |> Ecto.Changeset.optimistic_lock(:status, fn :pending -> new_status end)
    |> Ecto.Changeset.merge(changeset)
  end

  defp update_changeset(transaction, attrs),
    do: Transaction.finalized_changeset(transaction, attrs)

  @spec update_transition(Transaction.t(), map()) :: Types.trx_types()
  defp update_transition(%{status: :pending}, %{status: :posted}), do: :pending_to_posted
  defp update_transition(%{status: :pending}, %{status: :archived}), do: :pending_to_archived
  defp update_transition(%{status: :pending}, %{}), do: :pending_to_pending
end
