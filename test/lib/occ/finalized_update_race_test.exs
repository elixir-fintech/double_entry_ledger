defmodule DoubleEntryLedger.Occ.FinalizedUpdateRaceTest do
  @moduledoc """
  Real concurrency for the write-time guard on transaction updates
  (`TransactionStoreHelper.build_update/5`): an update whose write waits on
  another writer's uncommitted post must not apply once that post commits.

  The sandbox cannot show this. It runs a test on one connection inside one
  transaction that never commits, so no second writer ever holds a row lock
  the first one waits on. Here the ledger is committed for real, the other
  writer is a raw Postgrex "probe" connection that holds the transaction row
  in an open transaction, and the update runs on a connection of its own
  outside the sandbox.

  The probe only flips the transaction row and deletes its lookup row; it does
  not touch the accounts. Their versions therefore stay current, so nothing
  but the guard on the transaction row can stop the update.

  Committed rows outlive the sandbox, so the ledger is deleted again in an
  `on_exit`, over a fresh connection.
  """
  use DoubleEntryLedger.RepoCase, async: false

  import DoubleEntryLedger.{AccountFixtures, CommandFixtures, InstanceFixtures, LeaseFixtures}

  alias DoubleEntryLedger.{Account, Transaction}

  alias DoubleEntryLedger.Workers.CommandWorker.{
    CreateTransactionCommandMap,
    UpdateTransactionCommandMap
  }

  alias Ecto.Adapters.SQL.Sandbox
  alias Ecto.Changeset

  @moduletag :capture_log

  @prefix DoubleEntryLedger.Config.schema_prefix()

  test "an update waiting on another writer's post is rejected for its state once that commits" do
    %{transaction: transaction, create: create} = ctx = committed_pending_transaction()
    update = update_transaction_command_map(ctx, %{command_map: create}, :posted)
    balances = balances(ctx)

    probe = probe_connection()
    post_without_commit(probe, transaction.id)

    waiting =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn -> UpdateTransactionCommandMap.process(update) end)
      end)

    assert :ok = await_blocked_transaction_update()
    commit_probe(probe)

    assert {:error, %Changeset{} = changeset} = Task.await(waiting, 15_000)

    assert %{payload: %{status: ["cannot update when in :posted state"]}} =
             Changeset.traverse_errors(changeset, fn {message, _opts} -> message end)

    assert balances(ctx) == balances
    assert Repo.get!(Transaction, transaction.id).status == :posted
  end

  # A ledger with four accounts and one pending transaction, committed outside
  # the sandbox so that other connections see it. The delete is registered
  # first: it then also runs when the set-up fails half-way.
  defp committed_pending_transaction do
    address = "race:" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    on_exit(fn -> delete_committed_ledger(address) end)

    Sandbox.unboxed_run(Repo, fn ->
      ctx = create_accounts(%{instance: instance_fixture(address: address)})
      create = create_transaction_command_map(ctx, :pending)
      {:ok, transaction, _command} = CreateTransactionCommandMap.process(create)

      Map.merge(ctx, %{transaction: transaction, create: create})
    end)
  end

  # The other writer: posts the transaction and deletes its lookup row in a
  # transaction left open, so the probe session holds both row locks. The
  # rollback is an `on_exit`, so the locks are also released when the test
  # fails; after the test's own commit it is a no-op.
  defp post_without_commit(probe, transaction_id) do
    Process.unlink(probe)

    on_exit(fn ->
      rollback_probe(probe)
      GenServer.stop(probe)
    end)

    dumped = Ecto.UUID.dump!(transaction_id)
    Postgrex.query!(probe, "BEGIN", [])

    %Postgrex.Result{num_rows: 1} =
      Postgrex.query!(
        probe,
        "UPDATE #{@prefix}.transactions SET status = 'posted' WHERE id = $1",
        [dumped]
      )

    %Postgrex.Result{num_rows: 1} =
      Postgrex.query!(
        probe,
        "DELETE FROM #{@prefix}.pending_transaction_lookup WHERE transaction_id = $1",
        [dumped]
      )

    :ok
  end

  # Polls until a session is waiting for a lock in an UPDATE of the
  # transactions table: the update has reached its write and is blocked by the
  # probe. Gives up after about five seconds.
  #
  # `Repo` is the sandbox connection, which stays in one transaction, and
  # PostgreSQL keeps the first `pg_stat_activity` snapshot a transaction
  # reads until it ends. Each poll clears that snapshot first; without it
  # every poll would see the sessions as they were at the first one.
  defp await_blocked_transaction_update(attempts \\ 250)
  defp await_blocked_transaction_update(0), do: :timeout

  defp await_blocked_transaction_update(attempts) do
    Repo.query!("SELECT pg_stat_clear_snapshot()")

    %{rows: [[blocked]]} =
      Repo.query!("""
      SELECT count(*)
      FROM pg_stat_activity
      WHERE datname = current_database()
        AND wait_event_type = 'Lock'
        AND query LIKE 'UPDATE "#{@prefix}"."transactions"%'
      """)

    if blocked > 0 do
      :ok
    else
      Process.sleep(20)
      await_blocked_transaction_update(attempts - 1)
    end
  end

  # Posted, pending and available balances of every account, as committed.
  defp balances(%{accounts: accounts}) do
    Enum.map(accounts, fn %{id: id} ->
      account = Repo.get!(Account, id)
      {account.posted.amount, account.pending.amount, account.available}
    end)
  end

  # Deletes everything committed for the ledger at `address`, children first:
  # none of these foreign keys cascades from the instance.
  defp delete_committed_ledger(address) do
    cleaner = probe_connection()
    Postgrex.query!(cleaner, "SET lock_timeout = '5s'", [])
    instance = "(SELECT id FROM #{@prefix}.instances WHERE address = $1)"
    accounts = "(SELECT id FROM #{@prefix}.accounts WHERE instance_id IN #{instance})"
    transactions = "(SELECT id FROM #{@prefix}.transactions WHERE instance_id IN #{instance})"

    Enum.each(
      [
        "pending_transaction_lookup WHERE instance_id IN #{instance}",
        "balance_history_entries WHERE account_id IN #{accounts}",
        "journal_events WHERE instance_id IN #{instance}",
        "entries WHERE transaction_id IN #{transactions}",
        "idempotency_keys WHERE instance_id IN #{instance}",
        "transactions WHERE instance_id IN #{instance}",
        "commands WHERE instance_id IN #{instance}",
        "accounts WHERE instance_id IN #{instance}",
        "instances WHERE address = $1"
      ],
      &Postgrex.query!(cleaner, "DELETE FROM #{@prefix}." <> &1, [address])
    )

    GenServer.stop(cleaner)
    :ok
  end
end
