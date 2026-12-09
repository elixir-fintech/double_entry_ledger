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

  The committed ledger is deleted again by `CommittedLedgerFixtures`.
  """
  use DoubleEntryLedger.RepoCase, async: false

  import DoubleEntryLedger.{
    AccountFixtures,
    CommandFixtures,
    CommittedLedgerFixtures,
    InstanceFixtures,
    LeaseFixtures
  }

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

    assert :ok = await_blocked_update("transactions")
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
    address = committed_ledger_address()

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

  # Posted, pending and available balances of every account, as committed.
  defp balances(%{accounts: accounts}) do
    Enum.map(accounts, fn %{id: id} ->
      account = Repo.get!(Account, id)
      {account.posted.amount, account.pending.amount, account.available}
    end)
  end
end
