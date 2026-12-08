defmodule DoubleEntryLedger.UpdateTransactionCommandTest do
  @moduledoc """
  This module tests the UpdateTransactionCommand module.
  """
  use ExUnit.Case
  import Mox

  use DoubleEntryLedger.RepoCase

  import DoubleEntryLedger.CommandFixtures
  import DoubleEntryLedger.AccountFixtures
  import DoubleEntryLedger.InstanceFixtures
  import DoubleEntryLedger.LeaseFixtures

  alias DoubleEntryLedger.{Command, PendingTransactionLookup, Repo, Transaction}
  alias DoubleEntryLedger.Command.{IdempotencyKey, TransactionData}
  alias DoubleEntryLedger.Workers.CommandWorker

  alias DoubleEntryLedger.Workers.CommandWorker.{
    CreateTransactionCommand,
    UpdateTransactionCommand
  }

  alias DoubleEntryLedger.CommandQueue.Scheduling
  alias DoubleEntryLedger.Stores.CommandStore

  doctest UpdateTransactionCommand

  describe "process/1" do
    setup [:create_instance, :create_accounts]

    test "process update command successfully for simple update to posted",
         %{instance: inst} = ctx do
      %{command: pending_command} = new_create_transaction_command(ctx, :pending)

      {:ok, pending_transaction, %{command_map: %{source: s, source_idempk: s_id}}} =
        CreateTransactionCommand.process(pending_command)

      assert return_available_balances(ctx) == [0, 0]
      assert return_pending_balances(ctx) == [100, 100]
      {:ok, command} = new_update_transaction_command(s, s_id, inst.address, :posted)

      {:ok, transaction, processed_command} = UpdateTransactionCommand.process(command)
      shared_command_asserts(transaction, processed_command, pending_transaction)
      assert return_available_balances(ctx) == [100, 100]
      assert return_pending_balances(ctx) == [0, 0]
      assert transaction.status == :posted
    end

    test "process update command successfully for simple update to :archived",
         %{instance: inst} = ctx do
      %{command: pending_command} = new_create_transaction_command(ctx, :pending)

      {:ok, pending_transaction, %{command_map: %{source: s, source_idempk: s_id}}} =
        CreateTransactionCommand.process(pending_command)

      assert return_available_balances(ctx) == [0, 0]
      assert return_pending_balances(ctx) == [100, 100]
      {:ok, command} = new_update_transaction_command(s, s_id, inst.address, :archived)

      {:ok, transaction, processed_command} = UpdateTransactionCommand.process(command)
      shared_command_asserts(transaction, processed_command, pending_transaction)
      assert return_available_balances(ctx) == [0, 0]
      assert return_pending_balances(ctx) == [0, 0]
      assert transaction.status == :archived
    end

    test "process update command successfully for changing entries and to :posted",
         %{instance: inst, accounts: [a1, a2 | _]} = ctx do
      %{command: pending_command} = new_create_transaction_command(ctx, :pending)

      {:ok, pending_transaction, %{command_map: %{source: s, source_idempk: s_id}}} =
        CreateTransactionCommand.process(pending_command)

      assert return_available_balances(ctx) == [0, 0]
      assert return_pending_balances(ctx) == [100, 100]

      {:ok, command} =
        new_update_transaction_command(s, s_id, inst.address, :posted, [
          %{account_address: a1.address, amount: 50, currency: "EUR"},
          %{account_address: a2.address, amount: 50, currency: "EUR"}
        ])

      {:ok, transaction, processed_command} = UpdateTransactionCommand.process(command)
      shared_command_asserts(transaction, processed_command, pending_transaction)
      assert return_available_balances(ctx) == [50, 50]
      assert return_pending_balances(ctx) == [0, 0]
      assert transaction.status == :posted
    end

    test "process update command successfully for changing entries and to :pending",
         %{instance: inst, accounts: [a1, a2 | _]} = ctx do
      %{command: pending_command} = new_create_transaction_command(ctx, :pending)

      {:ok, pending_transaction, %{command_map: %{source: s, source_idempk: s_id}}} =
        CreateTransactionCommand.process(pending_command)

      assert return_available_balances(ctx) == [0, 0]
      assert return_pending_balances(ctx) == [100, 100]

      {:ok, command} =
        new_update_transaction_command(s, s_id, inst.address, :pending, [
          %{account_address: a1.address, amount: 50, currency: "EUR"},
          %{account_address: a2.address, amount: 50, currency: "EUR"}
        ])

      {:ok, transaction, processed_command} = UpdateTransactionCommand.process(command)
      shared_command_asserts(transaction, processed_command, pending_transaction)
      assert return_pending_balances(ctx) == [50, 50]
      assert transaction.status == :pending
    end

    test "process update command successfully to :archived",
         %{instance: inst, accounts: [a1, a2 | _]} = ctx do
      %{command: pending_command} = new_create_transaction_command(ctx, :pending)

      {:ok, pending_transaction, %{command_map: %{source: s, source_idempk: s_id}}} =
        CreateTransactionCommand.process(pending_command)

      assert return_available_balances(ctx) == [0, 0]
      assert return_pending_balances(ctx) == [100, 100]

      {:ok, command} =
        new_update_transaction_command(s, s_id, inst.address, :archived, [
          %{account_address: a1.address, amount: 50, currency: "EUR"},
          %{account_address: a2.address, amount: 50, currency: "EUR"}
        ])

      {:ok, transaction, processed_command} = UpdateTransactionCommand.process(command)
      shared_command_asserts(transaction, processed_command, pending_transaction)
      assert return_pending_balances(ctx) == [0, 0]
      assert transaction.status == :archived
    end

    test ":pending_to_posted DELETEs the pending_transaction_lookup row",
         %{instance: inst} = ctx do
      %{command: pending_command} = new_create_transaction_command(ctx, :pending)

      {:ok, _tx, %{command_map: %{source: s, source_idempk: s_id}}} =
        CreateTransactionCommand.process(pending_command)

      assert Repo.get_by!(PendingTransactionLookup,
               instance_id: inst.id,
               source: s,
               source_idempk: s_id
             )

      {:ok, command} = new_update_transaction_command(s, s_id, inst.address, :posted)
      {:ok, _tx, _cmd} = UpdateTransactionCommand.process(command)

      refute Repo.get_by(PendingTransactionLookup,
               instance_id: inst.id,
               source: s,
               source_idempk: s_id
             )
    end

    test ":pending_to_archived DELETEs the pending_transaction_lookup row",
         %{instance: inst} = ctx do
      %{command: pending_command} = new_create_transaction_command(ctx, :pending)

      {:ok, _tx, %{command_map: %{source: s, source_idempk: s_id}}} =
        CreateTransactionCommand.process(pending_command)

      {:ok, command} = new_update_transaction_command(s, s_id, inst.address, :archived)
      {:ok, _tx, _cmd} = UpdateTransactionCommand.process(command)

      refute Repo.get_by(PendingTransactionLookup,
               instance_id: inst.id,
               source: s,
               source_idempk: s_id
             )
    end

    test ":pending_to_pending leaves the pending_transaction_lookup row intact",
         %{instance: inst, accounts: [a1, a2, _, _]} = ctx do
      %{command: pending_command} = new_create_transaction_command(ctx, :pending)

      {:ok, _tx, %{command_map: %{source: s, source_idempk: s_id}}} =
        CreateTransactionCommand.process(pending_command)

      {:ok, command} =
        new_update_transaction_command(s, s_id, inst.address, :pending, [
          %{account_address: a1.address, amount: 50, currency: "EUR"},
          %{account_address: a2.address, amount: 50, currency: "EUR"}
        ])

      {:ok, _tx, _cmd} = UpdateTransactionCommand.process(command)

      # Row still exists — tx is still :pending so the lookup is still
      # needed (a future update may still come).
      assert Repo.get_by!(PendingTransactionLookup,
               instance_id: inst.id,
               source: s,
               source_idempk: s_id
             )
    end

    test "dead letter when create command does not exist", %{instance: inst} do
      {:ok, command} = new_update_transaction_command("source", "1", inst.address, :posted)

      {:error, %{command_queue_item: cqi}} = UpdateTransactionCommand.process(command)
      assert cqi.status == :dead_letter

      [error | _] = cqi.errors

      assert error.message ==
               "create Command not found for Update Command (id: #{command.id})"
    end

    # A posted or archived transaction is final: the update can never apply,
    # so it is dead-lettered at once with the transaction's state in its
    # error. Like any update the transaction rejects, it takes no key.
    test "an update of a posted transaction is dead-lettered with the state in its error",
         %{instance: inst} = ctx do
      %{command: pending_command} = new_create_transaction_command(ctx, :pending)

      {:ok, _transaction, %{command_map: %{source: s, source_idempk: s_id}}} =
        CreateTransactionCommand.process(pending_command)

      {:ok, post} = new_update_transaction_command(s, s_id, inst.address, :posted)
      {:ok, _transaction, _command} = UpdateTransactionCommand.process(post)
      {:ok, post_again} = new_update_transaction_command(s, s_id, inst.address, :posted)

      assert {:error, %Command{command_queue_item: cqi}} =
               UpdateTransactionCommand.process(post_again)

      assert cqi.status == :dead_letter
      assert [error | _] = cqi.errors
      assert error.message =~ "cannot update when in :posted state"
      assert key_count(post_again) == 0
    end

    test "an update of an archived transaction is dead-lettered with the state in its error",
         %{instance: inst} = ctx do
      %{command: pending_command} = new_create_transaction_command(ctx, :pending)

      {:ok, _transaction, %{command_map: %{source: s, source_idempk: s_id}}} =
        CreateTransactionCommand.process(pending_command)

      {:ok, archive} = new_update_transaction_command(s, s_id, inst.address, :archived)
      {:ok, _transaction, _command} = UpdateTransactionCommand.process(archive)
      {:ok, post} = new_update_transaction_command(s, s_id, inst.address, :posted)

      assert {:error, %Command{command_queue_item: cqi}} = UpdateTransactionCommand.process(post)

      assert cqi.status == :dead_letter
      assert [error | _] = cqi.errors
      assert error.message =~ "cannot update when in :archived state"
      assert key_count(post) == 0
    end

    test "back to pending when create command is still pending", %{instance: inst} = ctx do
      %{command: %{id: e_id, command_map: %{source: s, source_idempk: s_id}}} =
        new_create_transaction_command(ctx, :pending)

      {:ok, command} = new_update_transaction_command(s, s_id, inst.address, :posted)

      {:ok, processing_command} =
        Scheduling.claim_command_for_processing(command.id, test_grant(inst.id))

      {:error, %{command_queue_item: eqm}} = UpdateTransactionCommand.process(processing_command)
      assert eqm.status == :pending

      [error | _] = eqm.errors

      assert error.message ==
               "create Command (id: #{e_id}, status: pending) not yet processed for Update Command (id: #{command.id})"
    end

    test "a reverted update is applied once its create is processed", %{instance: inst} = ctx do
      %{command: %{command_map: %{source: s, source_idempk: s_id}} = create_command} =
        new_create_transaction_command(ctx, :pending)

      {:ok, update_command} = new_update_transaction_command(s, s_id, inst.address, :posted)

      assert {:error, %Command{command_queue_item: %{status: :pending}}} =
               CommandWorker.process_command_with_id(update_command.id)

      assert {:ok, _transaction, _command} =
               CommandWorker.process_command_with_id(create_command.id)

      assert {:ok, %Transaction{status: :posted},
              %Command{command_queue_item: %{status: :processed}}} =
               CommandWorker.process_command_with_id(update_command.id)
    end

    test "back to pending when create command failed", %{instance: inst} = ctx do
      %{command: %{command_map: %{source: s, source_idempk: s_id}} = pending_command} =
        new_create_transaction_command(ctx, :pending)

      {:error, failed_create_command} =
        Scheduling.schedule_retry_with_reason(
          pending_command,
          "some reason",
          :failed
        )

      {:ok, command} = new_update_transaction_command(s, s_id, inst.address, :posted)

      {:error, %{command_queue_item: eqm}} = UpdateTransactionCommand.process(command)
      assert eqm.status == :pending

      [error | _] = eqm.errors

      assert failed_create_command.command_queue_item.status == :failed

      assert error.message ==
               "create Command (id: #{pending_command.id}, status: failed) not yet processed for Update Command (id: #{command.id})"
    end

    test "dead_letter when create command in dead_letter", %{instance: inst} = ctx do
      %{command: %{command_map: %{source: s, source_idempk: s_id}} = pending_command} =
        new_create_transaction_command(ctx, :pending)

      Scheduling.build_mark_as_dead_letter(
        pending_command,
        "some reason"
      )
      |> DoubleEntryLedger.Repo.update!()

      {:ok, command} = new_update_transaction_command(s, s_id, inst.address, :posted)

      {:error, %{command_queue_item: eqm}} = UpdateTransactionCommand.process(command)
      assert eqm.status == :dead_letter

      [error | _] = eqm.errors

      assert error.message ==
               "create Command (id: #{pending_command.id}) in dead_letter for Update Command (id: #{command.id})"
    end

    test "dead_letter when transaction_map_error", %{instance: inst, accounts: [a | _]} = ctx do
      %{command: %{command_map: %{source: s, source_idempk: s_id}}} =
        new_create_transaction_command(ctx, :pending)

      {:ok, command} =
        CommandStore.create(
          transaction_command_attrs(
            action: :update_transaction,
            source: s,
            source_idempk: s_id,
            update_idempk: "1",
            instance_address: inst.address,
            payload: %TransactionData{
              status: :posted,
              entries: [
                %{account_address: a.address, amount: 100, currency: "EUR"},
                %{account_address: "nonexisting:account", amount: 100, currency: "EUR"}
              ]
            }
          )
        )

      {:error, %{command_queue_item: eqm}} = UpdateTransactionCommand.process(command)
      assert eqm.status == :dead_letter

      [error | _] = eqm.errors

      assert error.message == ":some_accounts_not_found"
    end

    # The key refuses a re-send of the same unmappable update; a corrected
    # update is sent with a fresh update_idempk.
    test "an unmappable update takes its key", %{instance: inst, accounts: [a | _]} = ctx do
      %{command: %{command_map: %{source: s, source_idempk: s_id}}} =
        new_create_transaction_command(ctx, :pending)

      update = insert_unmappable_update(inst, a, s, s_id)

      {:error, %{command_queue_item: %{status: :dead_letter}}} =
        UpdateTransactionCommand.process(update)

      assert key_count(update) == 1
    end

    test "a re-sent unmappable update is refused", %{instance: inst, accounts: [a | _]} = ctx do
      %{command: %{command_map: %{source: s, source_idempk: s_id}}} =
        new_create_transaction_command(ctx, :pending)

      first = insert_unmappable_update(inst, a, s, s_id)
      replay = insert_unmappable_update(inst, a, s, s_id)

      {:error, %{command_queue_item: %{status: :dead_letter}}} =
        UpdateTransactionCommand.process(first)

      assert {:error, %Command{command_queue_item: %{status: :dead_letter}}} =
               UpdateTransactionCommand.process(replay)
    end

    test "update command with last retry that fails", %{instance: inst} = ctx do
      %{command: pending_command} = new_create_transaction_command(ctx, :pending)

      {:ok, _pending_transaction, %{command_map: %{source: s, source_idempk: s_id}}} =
        CreateTransactionCommand.process(pending_command)

      {:ok, command} = new_update_transaction_command(s, s_id, inst.address, :posted)

      DoubleEntryLedger.MockRepo
      |> expect(:update, 5, fn _changeset ->
        # simulate a conflict when adding the transaction
        raise Ecto.StaleEntryError, action: :update_transaction, changeset: %Ecto.Changeset{}
      end)
      |> expect(:update!, 7, fn changeset ->
        # simulate a conflict when adding the transaction
        Repo.update!(changeset)
      end)
      |> expect(:transaction, 6, fn multi ->
        # the transaction has to be handled by the Repo
        Repo.transaction(multi)
      end)

      {:error, %{command_queue_item: eqm} = updated_command} =
        UpdateTransactionCommand.process(command, DoubleEntryLedger.MockRepo)

      assert eqm.status == :occ_timeout
      assert eqm.occ_retry_count == 5
      %{transaction: nil} = Repo.preload(updated_command, :transaction)
      assert eqm.processing_completed_at != nil
      assert length(eqm.errors) == 5
      assert eqm.retry_count == 0
      assert eqm.next_retry_after != nil

      assert [%{message: "OCC conflict: Max number of 5 retries reached"} | _] =
               eqm.errors
    end

    test "when transaction can't be created for other reasons", %{instance: inst} = ctx do
      %{command: pending_command} = new_create_transaction_command(ctx, :pending)

      {:ok, _pending_transaction, %{command_map: %{source: s, source_idempk: s_id}}} =
        CreateTransactionCommand.process(pending_command)

      {:ok, command} =
        new_update_transaction_command(s, s_id, inst.address, :posted)

      DoubleEntryLedger.MockRepo
      |> expect(:update, fn changeset ->
        # simulate a conflict when adding the transaction
        {:error, Ecto.Changeset.add_error(changeset, :entries, ":conflict")}
      end)
      |> expect(:transaction, fn multi ->
        # the transaction has to be handled by the Repo
        Repo.transaction(multi)
      end)

      assert {:error, %Command{command_queue_item: eqm}} =
               UpdateTransactionCommand.process(
                 command,
                 DoubleEntryLedger.MockRepo
               )

      assert eqm.status == :dead_letter

      assert [
               %{
                 message:
                   "TransactionCommandResponseHandler: Transaction changeset failed %{entries: [\":conflict\"]}"
               }
               | _
             ] =
               eqm.errors
    end
  end

  # Another writer posts the transaction between this update's read and its
  # write. The update's guarded write then matches no pending row, the
  # attempt is retried as stale, and the retry finds the transaction final.
  #
  # The sandbox has one connection, so the other writer's post is played
  # twice. Inside the first attempt it only flips the transaction row, which
  # leaves the account versions fresh, so nothing but the write-time guard
  # can stop the update; the attempt's rollback undoes the flip. Before the
  # retry it is posted for real. Without the guard the first attempt's write
  # goes through and the run crashes on the next step, which the mock repo
  # does not implement (`insert_all/3`).
  describe "process/2 racing another writer" do
    setup [:create_instance, :create_accounts, :verify_on_exit!]

    test "an update of a transaction posted during its first attempt is dead-lettered for its state",
         %{instance: inst} = ctx do
      %{command: pending_command} = new_create_transaction_command(ctx, :pending)

      {:ok, transaction, %{command_map: %{source: s, source_idempk: s_id}}} =
        CreateTransactionCommand.process(pending_command)

      {:ok, winner} = new_update_transaction_command(s, s_id, inst.address, :posted)
      {:ok, loser} = new_update_transaction_command(s, s_id, inst.address, :posted)

      DoubleEntryLedger.MockRepo
      |> expect(:update, fn changeset ->
        {1, _} =
          Repo.update_all(from(t in Transaction, where: t.id == ^transaction.id),
            set: [status: :posted]
          )

        Repo.update(changeset)
      end)
      |> expect(:transaction, fn multi -> Repo.transaction(multi) end)
      |> expect(:transaction, fn multi ->
        {:ok, _transaction, _command} = UpdateTransactionCommand.process(winner)
        Repo.transaction(multi)
      end)
      |> stub(:update, &Repo.update/1)
      |> stub(:update!, &Repo.update!/1)
      |> stub(:transaction, &Repo.transaction/1)

      assert {:error, %Command{command_queue_item: cqi}} =
               UpdateTransactionCommand.process(loser, DoubleEntryLedger.MockRepo)

      assert cqi.status == :dead_letter
      assert [error | _] = cqi.errors
      assert error.message =~ "cannot update when in :posted state"
      assert return_posted_balances(ctx) == [100, 100]
      assert return_pending_balances(ctx) == [0, 0]
    end
  end

  defp shared_command_asserts(transaction, processed_command, pending_transaction) do
    assert processed_command.command_queue_item.status == :processed

    %{transaction: processed_transaction} =
      processed_command = Repo.preload(processed_command, :transaction)

    assert processed_transaction.id == pending_transaction.id
    assert transaction.id == pending_transaction.id
    assert processed_command.command_queue_item.processing_completed_at != nil
  end

  # An update on `s`/`s_id` whose second entry names an account that does
  # not exist, so the transformer cannot map it.
  defp insert_unmappable_update(inst, account, s, s_id) do
    {:ok, command} =
      CommandStore.create(
        transaction_command_attrs(
          action: :update_transaction,
          source: s,
          source_idempk: s_id,
          update_idempk: "unmappable-1",
          instance_address: inst.address,
          payload: %TransactionData{
            status: :posted,
            entries: [
              %{account_address: account.address, amount: 100, currency: "EUR"},
              %{account_address: "nonexisting:account", amount: 100, currency: "EUR"}
            ]
          }
        )
      )

    command
  end

  defp key_count(%Command{instance_id: instance_id, command_map: command_map}) do
    key_hash =
      instance_id
      |> IdempotencyKey.changeset(command_map)
      |> Ecto.Changeset.fetch_change!(:key_hash)

    Repo.aggregate(
      from(k in IdempotencyKey, where: k.instance_id == ^instance_id and k.key_hash == ^key_hash),
      :count
    )
  end
end
