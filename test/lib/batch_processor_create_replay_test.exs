defmodule DoubleEntryLedger.BatchProcessorCreateReplayTest do
  @moduledoc """
  A re-sent `:create_transaction` (same `source` + `source_idempk`). Enqueue
  does not refuse a posted create, and the pending lookup row is gone once a
  pending transaction is finalized, so only the create's idempotency key
  refuses the replay: both paths must read it, and both must write it for
  every create they apply.
  """

  use ExUnit.Case
  use DoubleEntryLedger.RepoCase
  import Mox

  import DoubleEntryLedger.{AccountFixtures, InstanceFixtures}
  import Ecto.Query, only: [from: 2]

  alias DoubleEntryLedger.{Account, BatchProcessor, Command, CommandQueueItem, Transaction}
  alias DoubleEntryLedger.Command.{IdempotencyKey, TransactionData}
  alias DoubleEntryLedger.CommandFixtures
  alias DoubleEntryLedger.Stores.CommandStore
  alias DoubleEntryLedger.Workers.CommandWorker

  describe "replayed posted create" do
    setup [:create_instance, :create_accounts]

    test "batch -> batch: a re-sent create in a later batch is refused",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_create(inst, :posted, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([create])

      replay = insert_create(inst, :posted, a1, a2)

      assert {:ok, %{successes: [], failures: [failure]}} = BatchProcessor.run_batch([replay])

      assert failure.command_id == replay.id
      assert failure.reason == :idempotency_violation
      assert queue_status(replay) == :dead_letter
      assert Repo.aggregate(Transaction, :count) == 1
      assert Repo.get!(Account, a1.id).posted.amount == 100
    end

    test "batch -> single: a re-sent create on the single path is refused",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_create(inst, :posted, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([create])

      replay = insert_create(inst, :posted, a1, a2)

      assert {:error, %Command{id: replay_id}} = CommandWorker.process_command_with_id(replay.id)

      assert replay_id == replay.id
      assert queue_status(replay) == :dead_letter
      assert Repo.aggregate(Transaction, :count) == 1
      assert Repo.get!(Account, a1.id).posted.amount == 100
    end

    test "single -> batch: a re-sent create in a batch is refused",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_create(inst, :posted, a1, a2)
      {:ok, _, _} = CommandWorker.process_command_with_id(create.id)

      replay = insert_create(inst, :posted, a1, a2)

      assert {:ok, %{successes: [], failures: [failure]}} = BatchProcessor.run_batch([replay])

      assert failure.command_id == replay.id
      assert failure.reason == :idempotency_violation
      assert queue_status(replay) == :dead_letter
      assert Repo.aggregate(Transaction, :count) == 1
      assert Repo.get!(Account, a1.id).posted.amount == 100
    end

    # Control: no batch on either side, so the idempotency key refuses the replay.
    test "single -> single: a re-sent create on the single path is refused",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_create(inst, :posted, a1, a2)
      {:ok, _, _} = CommandWorker.process_command_with_id(create.id)

      replay = insert_create(inst, :posted, a1, a2)

      assert {:error, %Command{id: replay_id}} = CommandWorker.process_command_with_id(replay.id)

      assert replay_id == replay.id
      assert queue_status(replay) == :dead_letter
      assert Repo.aggregate(Transaction, :count) == 1
      assert Repo.get!(Account, a1.id).posted.amount == 100
    end

    # A later copy in the same batch cannot be refused yet: the first copy's
    # key is not committed, and the first copy may still fail. It waits and
    # is refused (or applied) on its retry, once this batch has committed.
    test "same batch: a create behind a first copy that fails the fold is applied on its retry",
         %{instance: inst, accounts: [a1, a2, a3, a4]} do
      overdraft = insert_overdraft(inst, a3, a4)
      create = insert_create(inst, :posted, a1, a2)

      assert {:ok, %{successes: [], failures: failures}} =
               BatchProcessor.run_batch([overdraft, create])

      by_id = Map.new(failures, &{&1.command_id, &1.reason})
      assert {:balance_change_error, :available, _} = by_id[overdraft.id]
      assert by_id[create.id] == {:duplicate_in_batch, overdraft.id}
      assert queue_status(create) == :pending

      assert {:ok, %{successes: [success], failures: []}} =
               BatchProcessor.run_batch([reload(create)])

      assert success.command_id == create.id
      assert Repo.get!(Account, a1.id).posted.amount == 100
    end

    test "same batch: the second of two identical creates waits for the first",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      first = insert_create(inst, :posted, a1, a2)
      second = insert_create(inst, :posted, a1, a2)

      assert {:ok, %{successes: [success], failures: [failure]}} =
               BatchProcessor.run_batch([first, second])

      assert success.command_id == first.id
      assert failure.command_id == second.id
      assert failure.reason == {:duplicate_in_batch, first.id}
      assert queue_status(second) == :pending
      assert Repo.aggregate(Transaction, :count) == 1
      assert Repo.get!(Account, a1.id).posted.amount == 100
    end
  end

  # A refused replay is a duplicate whichever path refuses it, so each
  # reports `[:command, :idempotency_hit]` as the synchronous path does.
  describe "idempotency hit telemetry for a refused replay" do
    setup [:create_instance, :create_accounts]

    test "the single path reports the replay it dead-letters",
         %{instance: %{id: instance_id} = inst, accounts: [a1, a2, _, _]} do
      ref = attach_telemetry([:double_entry_ledger, :command, :idempotency_hit])
      create = insert_create(inst, :posted, a1, a2)
      {:ok, _, _} = CommandWorker.process_command_with_id(create.id)
      replay = insert_create(inst, :posted, a1, a2)

      {:error, %Command{}} = CommandWorker.process_command_with_id(replay.id)

      assert_receive {:telemetry_event, ^ref, _event, _measurements,
                      %{instance_id: ^instance_id, source: "src", source_idempk: "tx-1"}}
    end

    test "the batch reports the replay it dead-letters",
         %{instance: %{id: instance_id} = inst, accounts: [a1, a2, _, _]} do
      ref = attach_telemetry([:double_entry_ledger, :command, :idempotency_hit])
      create = insert_create(inst, :posted, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([create])
      replay = insert_create(inst, :posted, a1, a2)

      {:ok, %{failures: [%{reason: :idempotency_violation}]}} = BatchProcessor.run_batch([replay])

      assert_receive {:telemetry_event, ^ref, _event, _measurements,
                      %{instance_id: ^instance_id, source: "src", source_idempk: "tx-1"}}
    end
  end

  describe "replayed pending create after its transaction was finalized" do
    setup [:create_instance, :create_accounts]

    # Posting the transaction deletes its pending lookup row, so enqueue
    # accepts the replay and only the create's key can refuse it.
    test "batch -> batch: a re-sent pending create in a later batch is refused",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_create(inst, :pending, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([create])

      post = insert_post(inst, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([post])

      replay = insert_create(inst, :pending, a1, a2)

      assert {:ok, %{successes: [], failures: [failure]}} = BatchProcessor.run_batch([replay])

      assert failure.command_id == replay.id
      assert failure.reason == :idempotency_violation
      assert queue_status(replay) == :dead_letter
      assert Repo.aggregate(Transaction, :count) == 1
      assert Repo.get!(Account, a1.id).posted.amount == 100
      assert Repo.get!(Account, a1.id).pending.amount == 0
    end
  end

  describe "batch create idempotency keys" do
    setup [:create_instance, :create_accounts]

    test "an applied create takes its key",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_create(inst, :posted, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([create])

      assert key_count(create) == 1
    end

    # As on the single-command path, where the failed transaction insert
    # rolls the key back with it.
    test "a create refused by the fold takes no key",
         %{instance: inst, accounts: [_, _, a3, a4]} do
      overdraft = insert_overdraft(inst, a3, a4)

      assert {:ok, %{successes: [], failures: [failure]}} = BatchProcessor.run_batch([overdraft])
      assert {:balance_change_error, :available, _} = failure.reason
      assert key_count(overdraft) == 0
    end

    test "a refused replay leaves the one key and the one transaction",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_create(inst, :posted, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([create])

      replay = insert_create(inst, :posted, a1, a2)
      {:ok, %{successes: [], failures: [_]}} = BatchProcessor.run_batch([replay])

      assert key_count(replay) == 1
      assert Repo.aggregate(Transaction, :count) == 1
    end
  end

  # A payload the transformer cannot map (here: entries on accounts that do
  # not exist) never becomes mappable on retry. The single-command path
  # dead-letters it at once and commits its key with the dead letter, so a
  # re-send is refused; a corrected command is sent with a fresh key.
  describe "unmappable commands" do
    setup [:create_instance, :create_accounts]

    test "an unmappable create in a batch is dead-lettered at once",
         %{instance: inst} do
      unmappable = insert_unmappable(inst)

      assert {:ok, %{successes: [], failures: [failure]}} = BatchProcessor.run_batch([unmappable])
      assert {:transformer_error, _} = failure.reason
      assert queue_status(unmappable) == :dead_letter
    end

    test "an unmappable create in a batch takes its key",
         %{instance: inst} do
      unmappable = insert_unmappable(inst)

      {:ok, %{successes: [], failures: [_]}} = BatchProcessor.run_batch([unmappable])

      assert key_count(unmappable) == 1
    end

    test "batch -> batch: a re-sent unmappable create is refused",
         %{instance: inst} do
      first = insert_unmappable(inst)
      {:ok, %{successes: [], failures: [_]}} = BatchProcessor.run_batch([first])

      replay = insert_unmappable(inst)

      assert {:ok, %{successes: [], failures: [failure]}} = BatchProcessor.run_batch([replay])
      assert failure.command_id == replay.id
      assert failure.reason == :idempotency_violation
      assert queue_status(replay) == :dead_letter
      assert key_count(replay) == 1
    end

    test "single -> batch: a re-sent unmappable create is refused",
         %{instance: inst} do
      first = insert_unmappable(inst)
      {:error, %Command{}} = CommandWorker.process_command_with_id(first.id)

      replay = insert_unmappable(inst)

      assert {:ok, %{successes: [], failures: [failure]}} = BatchProcessor.run_batch([replay])
      assert failure.command_id == replay.id
      assert failure.reason == :idempotency_violation
      assert queue_status(replay) == :dead_letter
    end

    test "batch -> single: a re-sent unmappable create is refused",
         %{instance: inst} do
      first = insert_unmappable(inst)
      {:ok, %{successes: [], failures: [_]}} = BatchProcessor.run_batch([first])

      replay = insert_unmappable(inst)

      assert {:error, %Command{id: replay_id}} = CommandWorker.process_command_with_id(replay.id)
      assert replay_id == replay.id
      assert queue_status(replay) == :dead_letter
    end

    # Control: no batch on either side.
    test "single -> single: a re-sent unmappable create is refused",
         %{instance: inst} do
      first = insert_unmappable(inst)
      {:error, %Command{}} = CommandWorker.process_command_with_id(first.id)

      replay = insert_unmappable(inst)

      assert {:error, %Command{}} = CommandWorker.process_command_with_id(replay.id)
      assert queue_status(first) == :dead_letter
      assert queue_status(replay) == :dead_letter
      assert key_count(replay) == 1
    end

    test "same batch: the second of two unmappable creates waits for the first",
         %{instance: inst} do
      first = insert_unmappable(inst)
      second = insert_unmappable(inst)

      assert {:ok, %{successes: [], failures: failures}} =
               BatchProcessor.run_batch([first, second])

      by_id = Map.new(failures, &{&1.command_id, &1.reason})
      assert {:transformer_error, _} = by_id[first.id]
      assert by_id[second.id] == {:duplicate_in_batch, first.id}
      assert queue_status(first) == :dead_letter
      assert queue_status(second) == :pending
      assert key_count(first) == 1
    end

    # Copies only differ in mappability when their payloads differ; the
    # unmappable copy must still be refused by the first copy's key in the
    # batch, not collide with it at write time.
    test "same batch: an unmappable create after a mappable copy waits for it",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      mappable = insert_create(inst, :posted, a1, a2)
      unmappable = insert_unmappable(inst)

      assert {:ok, %{successes: [success], failures: [failure]}} =
               BatchProcessor.run_batch([mappable, unmappable])

      assert success.command_id == mappable.id
      assert failure.command_id == unmappable.id
      assert failure.reason == {:duplicate_in_batch, mappable.id}
      assert queue_status(unmappable) == :pending
      assert Repo.aggregate(Transaction, :count) == 1
      assert key_count(mappable) == 1
    end

    test "same batch: a mappable create after an unmappable copy waits for it",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      unmappable = insert_unmappable(inst)
      mappable = insert_create(inst, :posted, a1, a2)

      assert {:ok, %{successes: [], failures: failures}} =
               BatchProcessor.run_batch([unmappable, mappable])

      by_id = Map.new(failures, &{&1.command_id, &1.reason})
      assert {:transformer_error, _} = by_id[unmappable.id]
      assert by_id[mappable.id] == {:duplicate_in_batch, unmappable.id}
      assert queue_status(unmappable) == :dead_letter
      assert queue_status(mappable) == :pending
      assert Repo.aggregate(Transaction, :count) == 0
      assert key_count(unmappable) == 1
    end

    test "an unmappable update in a batch is dead-lettered at once",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_create(inst, :pending, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([create])

      update = insert_unmappable_update(inst)

      assert {:ok, %{successes: [], failures: [failure]}} = BatchProcessor.run_batch([update])
      assert failure.command_id == update.id
      assert {:transformer_error, _} = failure.reason
      assert queue_status(update) == :dead_letter
    end

    test "an unmappable update in a batch takes its key",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_create(inst, :pending, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([create])

      update = insert_unmappable_update(inst)
      {:ok, %{successes: [], failures: [_]}} = BatchProcessor.run_batch([update])

      assert key_count(update) == 1
    end

    test "batch -> batch: a re-sent unmappable update is refused",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_create(inst, :pending, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([create])

      first = insert_unmappable_update(inst)
      {:ok, %{successes: [], failures: [_]}} = BatchProcessor.run_batch([first])

      replay = insert_unmappable_update(inst)

      assert {:ok, %{successes: [], failures: [failure]}} = BatchProcessor.run_batch([replay])
      assert failure.command_id == replay.id
      assert failure.reason == :idempotency_violation
      assert queue_status(replay) == :dead_letter
      assert key_count(replay) == 1
    end

    test "single -> batch: a re-sent unmappable update is refused",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_create(inst, :pending, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([create])

      first = insert_unmappable_update(inst)
      {:error, %Command{}} = CommandWorker.process_command_with_id(first.id)

      replay = insert_unmappable_update(inst)

      assert {:ok, %{successes: [], failures: [failure]}} = BatchProcessor.run_batch([replay])
      assert failure.command_id == replay.id
      assert failure.reason == :idempotency_violation
      assert queue_status(replay) == :dead_letter
    end

    test "batch -> single: a re-sent unmappable update is refused",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_create(inst, :pending, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([create])

      first = insert_unmappable_update(inst)
      {:ok, %{successes: [], failures: [_]}} = BatchProcessor.run_batch([first])

      replay = insert_unmappable_update(inst)

      assert {:error, %Command{id: replay_id}} = CommandWorker.process_command_with_id(replay.id)
      assert replay_id == replay.id
      assert queue_status(replay) == :dead_letter
    end

    test "same batch: the second of two unmappable updates waits for the first",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_create(inst, :pending, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([create])

      first = insert_unmappable_update(inst)
      second = insert_unmappable_update(inst)

      assert {:ok, %{successes: [], failures: failures}} =
               BatchProcessor.run_batch([first, second])

      by_id = Map.new(failures, &{&1.command_id, &1.reason})
      assert {:transformer_error, _} = by_id[first.id]
      assert by_id[second.id] == {:duplicate_in_batch, first.id}
      assert queue_status(first) == :dead_letter
      assert queue_status(second) == :pending
      assert key_count(first) == 1
    end

    test "same batch: an unmappable update after a mappable copy waits for it",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_create(inst, :pending, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([create])

      mappable = insert_post(inst, a1, a2)
      unmappable = insert_unmappable_update(inst)

      assert {:ok, %{successes: [success], failures: [failure]}} =
               BatchProcessor.run_batch([mappable, unmappable])

      assert success.command_id == mappable.id
      assert failure.command_id == unmappable.id
      assert failure.reason == {:duplicate_in_batch, mappable.id}
      assert queue_status(unmappable) == :pending
      assert Repo.get!(Account, a1.id).posted.amount == 100
      assert key_count(mappable) == 1
    end

    test "same batch: a mappable update after an unmappable copy waits for it",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_create(inst, :pending, a1, a2)
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([create])

      unmappable = insert_unmappable_update(inst)
      mappable = insert_post(inst, a1, a2)

      assert {:ok, %{successes: [], failures: failures}} =
               BatchProcessor.run_batch([unmappable, mappable])

      by_id = Map.new(failures, &{&1.command_id, &1.reason})
      assert {:transformer_error, _} = by_id[unmappable.id]
      assert by_id[mappable.id] == {:duplicate_in_batch, unmappable.id}
      assert queue_status(unmappable) == :dead_letter
      assert queue_status(mappable) == :pending
      assert Repo.get!(Account, a1.id).posted.amount == 0
      assert key_count(unmappable) == 1
    end
  end

  # The batch reads the keys before it writes. A key taken in between (here
  # inserted when the account preload runs, standing in for a concurrent
  # single-command write) must refuse that create on the retry, not abort the
  # batch.
  describe "create key taken between the batch's read and its write" do
    setup [:create_instance, :create_accounts, :verify_on_exit!]

    test "the retry refuses the create and writes no transaction",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      create = insert_create(inst, :posted, a1, a2)

      {:ok, agent} = Agent.start(fn -> 0 end)
      on_exit(fn -> Agent.stop(agent) end)

      stub(DoubleEntryLedger.MockRepo, :transaction, fn fun -> Repo.transaction(fun) end)
      stub(DoubleEntryLedger.MockRepo, :query!, fn sql, params -> Repo.query!(sql, params) end)

      # repo.all calls for one create: keys (0), accounts (1).
      stub(DoubleEntryLedger.MockRepo, :all, fn query ->
        n = Agent.get_and_update(agent, fn c -> {c, c + 1} end)
        maybe_take_key(n, create)
        Repo.all(query)
      end)

      ref = attach_telemetry([:double_entry_ledger, :batch, :processed])

      assert {:ok, %{successes: [], failures: [failure]}} =
               BatchProcessor.run_batch([create], DoubleEntryLedger.MockRepo)

      # The write saw the key and retried once; the retry refused the create.
      assert_receive {:telemetry_event, ^ref, [:double_entry_ledger, :batch, :processed],
                      %{retry_count: 1, success_count: 0, failure_count: 1}, _meta}

      assert failure.command_id == create.id
      assert failure.reason == :idempotency_violation
      assert Repo.aggregate(Transaction, :count) == 0
      assert key_count(create) == 1
    end
  end

  # Take the create's key on the account preload of the first attempt only.
  defp maybe_take_key(1, command), do: Repo.insert!(key_changeset(command))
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

  defp reload(command) do
    Command
    |> Repo.get!(command.id)
    |> Repo.preload(:command_queue_item)
  end

  defp queue_status(command) do
    Repo.get!(CommandQueueItem, command.command_queue_item.id).status
  end

  # Every command targets the same transaction (source "src", source_idempk
  # "tx-1"); the regular payload moves 100 EUR from a2 to a1.
  defp insert_create(inst, status, a1, a2) do
    insert_command(inst, :create_transaction, nil, status, entries(a1.address, a2.address, 100))
  end

  defp insert_post(inst, a1, a2) do
    insert_command(
      inst,
      :update_transaction,
      "post-1",
      :posted,
      entries(a1.address, a2.address, 100)
    )
  end

  # a3 and a4 have `negative_limit: 0`; these amounts take both below zero.
  defp insert_overdraft(inst, a3, a4) do
    insert_command(inst, :create_transaction, nil, :posted, entries(a3.address, a4.address, -100))
  end

  # The transformer cannot map entries on accounts that do not exist.
  defp insert_unmappable(inst) do
    insert_command(
      inst,
      :create_transaction,
      nil,
      :posted,
      entries("account:nope1", "account:nope2", 100)
    )
  end

  defp insert_unmappable_update(inst) do
    insert_command(
      inst,
      :update_transaction,
      "post-1",
      :posted,
      entries("account:nope1", "account:nope2", 100)
    )
  end

  defp entries(address1, address2, amount) do
    [
      %{account_address: address1, amount: amount, currency: "EUR"},
      %{account_address: address2, amount: amount, currency: "EUR"}
    ]
  end

  defp insert_command(inst, action, update_idempk, status, entries) do
    attrs =
      CommandFixtures.transaction_command_attrs(%{
        action: action,
        instance_address: inst.address,
        source: "src",
        source_idempk: "tx-1",
        update_idempk: update_idempk,
        payload: %TransactionData{status: status, entries: entries}
      })

    {:ok, command} = CommandStore.create(attrs)

    Command
    |> Repo.get!(command.id)
    |> Repo.preload(:command_queue_item)
  end
end
