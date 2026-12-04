defmodule DoubleEntryLedger.BatchProcessorUpdateReplayTest do
  @moduledoc """
  Probe: a re-sent `:pending_to_pending` edit (same `update_idempk`) that runs
  after a newer edit. The single path refuses a replay through its idempotency
  key; the batch path writes no key and never reads one, and the transaction is
  still `:pending`, so whenever a batch is on either side nothing refuses it.
  """

  use ExUnit.Case
  use DoubleEntryLedger.RepoCase

  import DoubleEntryLedger.{AccountFixtures, InstanceFixtures}

  alias DoubleEntryLedger.{Account, BatchProcessor, Command}
  alias DoubleEntryLedger.Command.TransactionData
  alias DoubleEntryLedger.CommandFixtures
  alias DoubleEntryLedger.Stores.CommandStore
  alias DoubleEntryLedger.Workers.CommandWorker

  describe "replayed pending edit" do
    setup [:create_instance, :create_accounts]

    @tag :wip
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

    @tag :wip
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

    @tag :wip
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
