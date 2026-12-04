defmodule DoubleEntryLedger.BatchProcessorUpdateReplayTest do
  @moduledoc """
  A re-sent `:pending_to_pending` edit (same `update_idempk`) that runs after a
  newer edit. The transaction is still `:pending`, so only the update's
  idempotency key refuses the replay: both paths must read it, and both must
  write it for every update they apply.
  """

  use ExUnit.Case
  use DoubleEntryLedger.RepoCase
  import Mox

  import DoubleEntryLedger.{AccountFixtures, InstanceFixtures}
  import Ecto.Query, only: [from: 2]

  alias DoubleEntryLedger.{Account, BatchProcessor, Command, CommandQueueItem}
  alias DoubleEntryLedger.Command.{IdempotencyKey, TransactionData}
  alias DoubleEntryLedger.CommandFixtures
  alias DoubleEntryLedger.Stores.CommandStore
  alias DoubleEntryLedger.Workers.CommandWorker

  describe "replayed pending edit" do
    setup [:create_instance, :create_accounts]

    test "batch -> batch: a re-sent edit in a later batch is refused",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_command(inst, :create_transaction, nil, 100, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([create])

      edit_a = insert_command(inst, :update_transaction, "edit-a", 200, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([edit_a])

      edit_b = insert_command(inst, :update_transaction, "edit-b", 300, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([edit_b])

      assert Repo.get!(Account, a1.id).pending.amount == 300

      replay_a = insert_command(inst, :update_transaction, "edit-a", 200, a1, a2)

      assert {:ok, %{successes: [], failures: [%{command_id: replay_id}]}} =
               BatchProcessor.run_batch([replay_a])

      assert replay_id == replay_a.id
      assert Repo.get!(Account, a1.id).pending.amount == 300
    end

    test "batch -> single: a re-sent edit on the single path is refused",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_command(inst, :create_transaction, nil, 100, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([create])

      edit_a = insert_command(inst, :update_transaction, "edit-a", 200, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([edit_a])

      edit_b = insert_command(inst, :update_transaction, "edit-b", 300, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([edit_b])

      assert Repo.get!(Account, a1.id).pending.amount == 300

      replay_a = insert_command(inst, :update_transaction, "edit-a", 200, a1, a2)

      assert {:error, %Command{id: replay_id}} =
               CommandWorker.process_command_with_id(replay_a.id)

      assert replay_id == replay_a.id
      assert Repo.get!(Account, a1.id).pending.amount == 300
    end

    test "single -> batch: a re-sent edit in a batch is refused",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_command(inst, :create_transaction, nil, 100, a1, a2)
      {:ok, _, _} = CommandWorker.process_command_with_id(create.id)

      edit_a = insert_command(inst, :update_transaction, "edit-a", 200, a1, a2)
      {:ok, _, _} = CommandWorker.process_command_with_id(edit_a.id)

      edit_b = insert_command(inst, :update_transaction, "edit-b", 300, a1, a2)
      {:ok, _, _} = CommandWorker.process_command_with_id(edit_b.id)

      assert Repo.get!(Account, a1.id).pending.amount == 300

      replay_a = insert_command(inst, :update_transaction, "edit-a", 200, a1, a2)

      assert {:ok, %{successes: [], failures: [%{command_id: replay_id}]}} =
               BatchProcessor.run_batch([replay_a])

      assert replay_id == replay_a.id
      assert Repo.get!(Account, a1.id).pending.amount == 300
    end

    # Control: no batch on either side, so the idempotency key refuses the replay.
    test "single -> single: a re-sent edit on the single path is refused",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_command(inst, :create_transaction, nil, 100, a1, a2)
      {:ok, _, _} = CommandWorker.process_command_with_id(create.id)

      edit_a = insert_command(inst, :update_transaction, "edit-a", 200, a1, a2)
      {:ok, _, _} = CommandWorker.process_command_with_id(edit_a.id)

      edit_b = insert_command(inst, :update_transaction, "edit-b", 300, a1, a2)
      {:ok, _, _} = CommandWorker.process_command_with_id(edit_b.id)

      assert Repo.get!(Account, a1.id).pending.amount == 300

      replay_a = insert_command(inst, :update_transaction, "edit-a", 200, a1, a2)

      assert {:error, %Command{id: replay_id}} =
               CommandWorker.process_command_with_id(replay_a.id)

      assert replay_id == replay_a.id
      assert Repo.get!(Account, a1.id).pending.amount == 300
    end
  end

  describe "batch update idempotency keys" do
    setup [:create_instance, :create_accounts]

    test "a refused replay fails with :idempotency_violation and its queue item is :failed",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_command(inst, :create_transaction, nil, 100, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([create])

      edit_a = insert_command(inst, :update_transaction, "edit-a", 200, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([edit_a])

      replay_a = insert_command(inst, :update_transaction, "edit-a", 200, a1, a2)

      assert {:ok, %{successes: [], failures: [failure]}} = BatchProcessor.run_batch([replay_a])
      assert failure.reason == :idempotency_violation

      queue_item = Repo.get!(CommandQueueItem, replay_a.command_queue_item.id)
      assert queue_item.status == :failed
    end

    test "an applied update takes its key",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_command(inst, :create_transaction, nil, 100, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([create])

      edit_a = insert_command(inst, :update_transaction, "edit-a", 200, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([edit_a])

      assert key_count(edit_a) == 1
    end

    test "an update dead-lettered for a missing create takes its key",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      edit_a = insert_command(inst, :update_transaction, "edit-a", 200, a1, a2)

      assert {:ok, %{successes: [], failures: [failure]}} = BatchProcessor.run_batch([edit_a])
      assert failure.reason == :create_command_not_found

      queue_item = Repo.get!(CommandQueueItem, edit_a.command_queue_item.id)
      assert queue_item.status == :dead_letter
      assert key_count(edit_a) == 1
    end

    test "an update waiting for its unprocessed create takes no key",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      _create = insert_command(inst, :create_transaction, nil, 100, a1, a2)
      edit_a = insert_command(inst, :update_transaction, "edit-a", 200, a1, a2)

      assert {:ok, %{successes: [], failures: [failure]}} = BatchProcessor.run_batch([edit_a])
      assert failure.reason == :create_command_not_processed

      queue_item = Repo.get!(CommandQueueItem, edit_a.command_queue_item.id)
      assert queue_item.status == :pending
      assert key_count(edit_a) == 0
    end
  end

  # The batch reads the keys before it writes. A key taken in between (here
  # inserted when the account preload runs, standing in for a concurrent
  # single-command write) must refuse that update on the retry, not abort the
  # batch.
  describe "update key taken between the batch's read and its write" do
    setup [:create_instance, :create_accounts, :verify_on_exit!]

    test "the retry refuses the update and leaves the transaction unchanged",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_command(inst, :create_transaction, nil, 100, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([create])

      edit_a = insert_command(inst, :update_transaction, "edit-a", 200, a1, a2)

      {:ok, agent} = Agent.start(fn -> 0 end)
      on_exit(fn -> Agent.stop(agent) end)

      stub(DoubleEntryLedger.MockRepo, :transaction, fn fun -> Repo.transaction(fun) end)
      stub(DoubleEntryLedger.MockRepo, :query!, fn sql, params -> Repo.query!(sql, params) end)

      # repo.all calls for one update: lookups (0), keys (1), accounts (2).
      stub(DoubleEntryLedger.MockRepo, :all, fn query ->
        n = Agent.get_and_update(agent, fn c -> {c, c + 1} end)
        maybe_take_key(n, edit_a)
        Repo.all(query)
      end)

      ref = attach_telemetry([:double_entry_ledger, :batch, :processed])

      assert {:ok, %{successes: [], failures: [failure]}} =
               BatchProcessor.run_batch([edit_a], DoubleEntryLedger.MockRepo)

      # The write saw the key and retried once; the retry refused the update.
      assert_receive {:telemetry_event, ^ref, [:double_entry_ledger, :batch, :processed],
                      %{retry_count: 1, success_count: 0, failure_count: 1}, _meta}

      assert failure.command_id == edit_a.id
      assert failure.reason == :idempotency_violation
      assert Repo.get!(Account, a1.id).pending.amount == 100
      assert key_count(edit_a) == 1
    end
  end

  # Take the update's key on the account preload of the first attempt only.
  defp maybe_take_key(2, command), do: Repo.insert!(key_changeset(command))
  defp maybe_take_key(_n, _command), do: :ok

  defp key_changeset(%Command{instance_id: instance_id, command_map: command_map}) do
    IdempotencyKey.changeset(instance_id, command_map)
  end

  defp key_count(command) do
    key_hash = Ecto.Changeset.fetch_change!(key_changeset(command), :key_hash)

    Repo.aggregate(
      from(k in IdempotencyKey,
        where: k.instance_id == ^command.instance_id and k.key_hash == ^key_hash
      ),
      :count
    )
  end

  # Every command targets the same transaction (source "src", source_idempk
  # "tx-1"); the caller controls the update_idempk.
  defp insert_command(inst, action, update_idempk, amount, a1, a2) do
    attrs =
      CommandFixtures.transaction_command_attrs(%{
        action: action,
        instance_address: inst.address,
        source: "src",
        source_idempk: "tx-1",
        update_idempk: update_idempk,
        payload: %TransactionData{
          status: :pending,
          entries: [
            %{account_address: a1.address, amount: amount, currency: "EUR"},
            %{account_address: a2.address, amount: amount, currency: "EUR"}
          ]
        }
      })

    {:ok, command} = CommandStore.create(attrs)

    Command
    |> Repo.get!(command.id)
    |> Repo.preload(:command_queue_item)
  end
end
