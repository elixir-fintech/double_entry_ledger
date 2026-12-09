defmodule DoubleEntryLedger.Occ.BatchWriterRaceTest do
  @moduledoc """
  Real concurrency for the two write-time filters of the batch writer
  (`BatchTransactionStoreHelper.write_successes/3`), which writes a whole
  batch in one `WITH ...` statement:

    * `updated_accounts`: `WHERE a.lock_version = u.old_lv`
    * `updated_transactions`: `WHERE t.status = 'pending'`

  A batch whose write waits on another writer's uncommitted change must not
  apply over it once that commits: the filter drops the row, the count comes
  up short, `Ecto.StaleEntryError` sends the batch round
  `BatchProcessor.run_batch/2`'s retry, and the retry reads afresh.

  The batch reads its accounts before its write transaction, so the account
  filter stays essential even though the write first takes the accounts' row
  locks in id order (`TransactionStoreHelper.lock_accounts/1`): the batch
  waits in that lock, but its balances were read before the other writer
  committed.

  The batch runs on a real connection of its own outside the sandbox; the
  ledger and the commands are committed. For the account filter the other
  writer is the library's synchronous create; for the status filter it is a
  raw probe that leaves the accounts alone, so only the status filter can
  stop the batch.
  """
  use DoubleEntryLedger.RepoCase, async: false

  import DoubleEntryLedger.{CommandFixtures, CommittedLedgerFixtures, LeaseFixtures}

  alias DoubleEntryLedger.{Account, BatchProcessor, Command, Transaction}
  alias DoubleEntryLedger.Command.TransactionData
  alias DoubleEntryLedger.Stores.CommandStore
  alias DoubleEntryLedger.Workers.CommandWorker.CreateTransactionCommandMap
  alias Ecto.Adapters.SQL.Sandbox

  @moduletag :capture_log

  test "a batch waiting on another writer's balance change retries on the new balance" do
    ctx = committed_ledger()
    batched = stored_command(ctx, "batched", :posted)
    versions = lock_versions(ctx)
    attach_batch_telemetry()

    other =
      create_without_commit(fn ->
        CreateTransactionCommandMap.process(%{
          create_transaction_command_map(ctx, :posted)
          | source_idempk: "other"
        })
      end)

    batch = run_unboxed(fn -> BatchProcessor.run_batch([batched]) end)

    assert :ok = await_blocked_account_lock()
    commit_create(other)

    assert {:ok, %{successes: [%{command_id: command_id}], failures: []}} =
             Task.await(batch, 15_000)

    assert command_id == batched.id
    assert_received {:batch_processed, %{retry_count: 1, success_count: 1}}
    refute_received {:batch_processed, _}

    assert balances(ctx) == [{200, 0, 200}, {200, 0, 200}]
    assert lock_versions(ctx) == Enum.map(versions, &(&1 + 2))
  end

  test "a batch update waiting on another writer's post is refused for the state once that commits" do
    ctx = committed_ledger()
    transaction_id = committed_pending_transaction(ctx, "pending")
    update = stored_update(ctx, "pending")
    balances = balances(ctx)
    attach_batch_telemetry()

    probe = probe_connection()
    post_without_commit(probe, transaction_id)

    batch = run_unboxed(fn -> BatchProcessor.run_batch([update]) end)

    assert :ok = await_blocked_query("WITH %")
    commit_probe(probe)

    assert {:ok, %{successes: [], failures: [%{command_id: command_id, reason: reason}]}} =
             Task.await(batch, 15_000)

    assert command_id == update.id
    assert reason == :transaction_not_pending
    assert_received {:batch_processed, %{retry_count: 1, success_count: 0}}
    refute_received {:batch_processed, _}

    assert balances(ctx) == balances
    assert Repo.get!(Transaction, transaction_id).status == :posted
    assert queue_status(update) == :dead_letter
  end

  # A create of 100 on the first two accounts, enqueued and committed as a
  # command no processor claimed, with its queue item loaded.
  defp stored_command(%{instance: instance, accounts: [a1, a2, _, _]}, source_idempk, status) do
    Sandbox.unboxed_run(Repo, fn ->
      {:ok, command} =
        CommandStore.create(
          transaction_command_attrs(
            instance_address: instance.address,
            source_idempk: source_idempk,
            payload: %TransactionData{
              status: status,
              entries: [
                %{account_address: a1.address, amount: 100, currency: "EUR"},
                %{account_address: a2.address, amount: 100, currency: "EUR"}
              ]
            }
          )
        )

      Command |> Repo.get!(command.id) |> Repo.preload(:command_queue_item)
    end)
  end

  # A pending create, run through a batch and committed. Returns the
  # transaction id.
  defp committed_pending_transaction(ctx, source_idempk) do
    create = stored_command(ctx, source_idempk, :pending)

    Sandbox.unboxed_run(Repo, fn ->
      {:ok, %{successes: [%{transaction_id: transaction_id}], failures: []}} =
        BatchProcessor.run_batch([create])

      transaction_id
    end)
  end

  # A post of the pending create with `source_idempk`, enqueued and committed.
  defp stored_update(%{instance: instance, accounts: [a1, a2, _, _]}, source_idempk) do
    Sandbox.unboxed_run(Repo, fn ->
      {:ok, command} =
        new_update_transaction_command("source", source_idempk, instance.address, :posted, [
          %{account_address: a1.address, amount: 100, currency: "EUR"},
          %{account_address: a2.address, amount: 100, currency: "EUR"}
        ])

      Command |> Repo.get!(command.id) |> Repo.preload(:command_queue_item)
    end)
  end

  defp attach_batch_telemetry do
    handler_id = "batch-writer-race-#{inspect(make_ref())}"

    :telemetry.attach(
      handler_id,
      [:double_entry_ledger, :batch, :processed],
      &__MODULE__.forward_batch_processed/4,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  def forward_batch_processed(_event, measurements, _metadata, test) do
    send(test, {:batch_processed, measurements})
  end

  defp queue_status(%Command{id: id}) do
    Command
    |> Repo.get!(id)
    |> Repo.preload(:command_queue_item)
    |> Map.get(:command_queue_item)
    |> Map.get(:status)
  end

  # Posted, pending and available balances of the two accounts the commands
  # post to, as committed.
  defp balances(%{accounts: [a1, a2, _, _]}) do
    Enum.map([a1, a2], fn %{id: id} ->
      account = Repo.get!(Account, id)
      {account.posted.amount, account.pending.amount, account.available}
    end)
  end

  defp lock_versions(%{accounts: [a1, a2, _, _]}) do
    Enum.map([a1, a2], &Repo.get!(Account, &1.id).lock_version)
  end
end
