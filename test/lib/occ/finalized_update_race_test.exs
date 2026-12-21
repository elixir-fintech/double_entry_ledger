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

  In the last two tests the other writer is the library itself, so its post
  also releases the hold from the accounts' pending balances. The hold is the
  only one on them: the waiting update then finds nothing left to reverse, and
  must still be rejected for the transaction's state, not for the balance.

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
  alias DoubleEntryLedger.Stores.CommandStore

  alias DoubleEntryLedger.Workers.CommandWorker.{
    CreateTransactionCommandMap,
    UpdateTransactionCommand,
    UpdateTransactionCommandMap
  }

  alias Ecto.Adapters.SQL.Sandbox
  alias Ecto.Changeset

  @moduletag :capture_log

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

  # An edit changes the entries only, not the transaction row. The guard must
  # still run for it.
  test "an edit waiting on another writer's post is rejected for its state once that commits" do
    %{transaction: transaction, create: create} = ctx = committed_pending_transaction()
    edit = update_transaction_command_map(ctx, %{command_map: create}, :pending)
    balances = balances(ctx)

    probe = probe_connection()
    post_without_commit(probe, transaction.id)

    waiting = run_unboxed(fn -> UpdateTransactionCommandMap.process(edit) end)

    assert :ok = await_blocked_update("transactions")
    commit_probe(probe)

    assert {:error, %Changeset{} = changeset} = Task.await(waiting, 15_000)

    assert %{payload: %{status: ["cannot update when in :posted state"]}} =
             Changeset.traverse_errors(changeset, fn {message, _opts} -> message end)

    assert balances(ctx) == balances
    assert Repo.get!(Transaction, transaction.id).status == :posted
  end

  test "a post waiting on another client's post of the only hold is rejected for its state" do
    %{create: create} = ctx = committed_pending_transaction()
    first_post = update_transaction_command_map(ctx, %{command_map: create}, :posted)
    second_post = update_transaction_command_map(ctx, %{command_map: create}, :posted)

    first = create_without_commit(fn -> UpdateTransactionCommandMap.process(first_post) end)
    waiting = run_unboxed(fn -> UpdateTransactionCommandMap.process(second_post) end)

    assert :ok = await_blocked_account_lock()
    commit_create(first)

    assert {:error, %Changeset{} = changeset} = Task.await(waiting, 15_000)

    assert Changeset.traverse_errors(changeset, fn {message, _opts} -> message end) ==
             %{payload: %{status: ["cannot update when in :posted state"]}}

    assert [{50, 0, 50}, {50, 0, 50} | _] = balances(ctx)
  end

  test "a queued post waiting on another client's post of the only hold is dead-lettered for its state" do
    %{create: create} = ctx = committed_pending_transaction()
    first_post = update_transaction_command_map(ctx, %{command_map: create}, :posted)

    queued_post =
      stored_command(update_transaction_command_map(ctx, %{command_map: create}, :posted))

    first = create_without_commit(fn -> UpdateTransactionCommandMap.process(first_post) end)
    waiting = run_unboxed(fn -> UpdateTransactionCommand.process(queued_post) end)

    assert :ok = await_blocked_account_lock()
    commit_create(first)
    Task.await(waiting, 15_000)

    assert %{status: :dead_letter, errors: [%{"message" => message} | _]} =
             CommandStore.get_by_id(queued_post.id).command_queue_item

    assert message =~ "cannot update when in :posted state"
    assert [{50, 0, 50}, {50, 0, 50} | _] = balances(ctx)
  end

  # `command_map` enqueued and committed as a command no processor claimed.
  defp stored_command(command_map) do
    Sandbox.unboxed_run(Repo, fn ->
      {:ok, command} = CommandStore.create(command_map)
      CommandStore.get_by_id(command.id)
    end)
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

  # Posted, pending and available balances of every account, as committed.
  defp balances(%{accounts: accounts}) do
    Enum.map(accounts, fn %{id: id} ->
      account = Repo.get!(Account, id)
      {account.posted.amount, account.pending.amount, account.available}
    end)
  end
end
