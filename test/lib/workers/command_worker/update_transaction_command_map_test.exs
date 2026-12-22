defmodule DoubleEntryLedger.Workers.CommandWorker.UpdateTransactionCommandMapTest do
  @moduledoc """
  This module tests the TransactionCommandMap module.
  """
  use ExUnit.Case
  use DoubleEntryLedger.RepoCase

  import Mox

  import DoubleEntryLedger.CommandFixtures
  import DoubleEntryLedger.AccountFixtures
  import DoubleEntryLedger.InstanceFixtures

  alias DoubleEntryLedger.{Command, Transaction}
  alias DoubleEntryLedger.Command.IdempotencyKey
  alias DoubleEntryLedger.Command.TransactionCommandMap, as: TransactionCommandMapSchema
  alias DoubleEntryLedger.Stores.CommandStore
  alias DoubleEntryLedger.Workers.CommandWorker
  alias DoubleEntryLedger.Workers.CommandWorker.CreateTransactionCommand
  alias DoubleEntryLedger.Workers.CommandWorker.CreateTransactionCommandMap
  alias DoubleEntryLedger.Workers.CommandWorker.UpdateTransactionCommandMap
  alias Ecto.Changeset

  doctest UpdateTransactionCommandMap

  describe "process/1" do
    setup [:create_instance, :create_accounts]

    test "returns a changeset when the transaction map cannot be built", ctx do
      command_map = command_map_with_unknown_accounts(ctx, :update_transaction)

      assert {:error, %Changeset{} = changeset} =
               UpdateTransactionCommandMap.process(command_map)

      assert [input_command_map: {"no_accounts_found", []}] = changeset.errors
    end

    test "fails the same way the create path does for an unbuildable transaction map", ctx do
      assert {:error, %Changeset{}} =
               CreateTransactionCommandMap.process(
                 command_map_with_unknown_accounts(ctx, :create_transaction)
               )

      assert {:error, %Changeset{}} =
               UpdateTransactionCommandMap.process(
                 command_map_with_unknown_accounts(ctx, :update_transaction)
               )
    end

    test "update command for command_map, which should also create the command", ctx do
      %{command: pending_command} = new_create_transaction_command(ctx, :pending)

      {:ok, pending_transaction, _} =
        CreateTransactionCommand.process(pending_command)

      update_command = update_transaction_command_map(ctx, pending_command, :posted)

      {:ok, transaction, %{command_queue_item: cqi} = processed_command} =
        UpdateTransactionCommandMap.process(update_command)

      assert cqi.status == :processed

      %{transaction: processed_transaction} = Repo.preload(processed_command, :transaction)

      assert processed_transaction.id == transaction.id
      assert processed_transaction.id == pending_transaction.id
      assert cqi.processing_completed_at != nil
      assert transaction.status == :posted
    end

    test "return TransactionCommandMap changeset for a re-sent update of a posted transaction",
         ctx do
      %{command: pending_command} = new_create_transaction_command(ctx, :pending)
      {:ok, _transaction, _command} = CreateTransactionCommand.process(pending_command)
      update_map = update_transaction_command_map(ctx, pending_command, :posted)
      {:ok, _transaction, _command} = UpdateTransactionCommandMap.process(update_map)

      {:error, changeset} = UpdateTransactionCommandMap.process(update_map)
      assert %Changeset{data: %TransactionCommandMapSchema{}} = changeset
      assert Keyword.has_key?(changeset.errors, :key_hash)
    end

    test "a duplicate sent while the original waits for its create is refused once the original is applied",
         ctx do
      %{command: create_command} = new_create_transaction_command(ctx, :pending)
      update_map = update_transaction_command_map(ctx, create_command, :posted)

      {:error, %Command{id: original_id, command_queue_item: %{status: :pending}}} =
        UpdateTransactionCommandMap.process(update_map)

      assert {:error, %Command{id: duplicate_id, command_queue_item: %{status: :pending}}} =
               UpdateTransactionCommandMap.process(update_map)

      {:ok, _transaction, _command} = CommandWorker.process_command_with_id(create_command.id)

      assert {:ok, %Transaction{status: :posted}, _command} =
               CommandWorker.process_command_with_id(original_id)

      assert {:error, %Command{command_queue_item: %{status: :dead_letter}}} =
               CommandWorker.process_command_with_id(duplicate_id)
    end

    test "a reverted update map is applied by the queue once its create is processed", ctx do
      %{command: create_command} = new_create_transaction_command(ctx, :pending)
      update_map = update_transaction_command_map(ctx, create_command, :posted)

      {:error, %Command{id: update_id, command_queue_item: %{status: :pending}}} =
        UpdateTransactionCommandMap.process(update_map)

      {:ok, _transaction, _command} = CommandWorker.process_command_with_id(create_command.id)

      assert {:ok, %Transaction{status: :posted},
              %Command{command_queue_item: %{status: :processed}}} =
               CommandWorker.process_command_with_id(update_id)
    end

    test "dead letter when create command does not exist", ctx do
      telemetry_ref = attach_telemetry([:double_entry_ledger, :command, :dead_letter])
      command_map = create_transaction_command_map(ctx, :pending)

      update_transaction_command_map = %{
        command_map
        | update_idempk: Ecto.UUID.generate(),
          action: :update_transaction
      }

      {:error, %{id: command_id, command_queue_item: %{status: status, errors: [error | _]}}} =
        UpdateTransactionCommandMap.process(update_transaction_command_map)

      assert status == :dead_letter
      assert error.message =~ "create Command not found for Update Command (id:"

      assert_receive {:telemetry_event, ^telemetry_ref,
                      [:double_entry_ledger, :command, :dead_letter], _measurements,
                      %{command_id: ^command_id}}
    end

    test "update command for command_map, when create command not yet processed", ctx do
      %{command: pending_command} = new_create_transaction_command(ctx, :pending)
      update_command = update_transaction_command_map(ctx, pending_command, :posted)

      {:error, %{command_queue_item: eqm} = update_command} =
        UpdateTransactionCommandMap.process(update_command)

      assert eqm.status == :pending
      assert update_command.id != pending_command.id
      %{transaction: nil} = Repo.preload(update_command, :transaction)
      assert eqm.processing_completed_at == nil
      assert eqm.errors != []
    end

    test "update command is pending for command_map, when create command failed", ctx do
      %{command: %{command_queue_item: eqm1} = pending_command} =
        new_create_transaction_command(ctx, :pending)

      failed_command =
        pending_command
        |> Ecto.Changeset.change(%{})
        |> Ecto.Changeset.put_assoc(:command_queue_item, %{id: eqm1.id, status: :failed})
        |> Repo.update!()

      update_command = update_transaction_command_map(ctx, failed_command, :posted)

      {:error, %{command_queue_item: eqm}} = UpdateTransactionCommandMap.process(update_command)

      assert eqm.status == :pending
    end

    test "update command is dead_letter for command_map, when create command failed", ctx do
      %{command: pending_command} = new_create_transaction_command(ctx, :pending)

      pending_command.command_queue_item
      |> Ecto.Changeset.change(%{status: :dead_letter})
      |> Repo.update!()

      failed_command = Repo.preload(pending_command, :command_queue_item)

      update_command = update_transaction_command_map(ctx, failed_command, :posted)

      {:error, %{command_queue_item: cqi}} = UpdateTransactionCommandMap.process(update_command)

      assert cqi.status == :dead_letter
    end
  end

  TODO

  describe "process/2 with OCC timeout" do
    # , :verify_on_exit!]
    setup [:create_instance, :create_accounts]

    test "with last retry that fails", ctx do
      %{command: pending_command} = new_create_transaction_command(ctx, :pending)
      CreateTransactionCommand.process(pending_command)
      update_command = update_transaction_command_map(ctx, pending_command, :posted)

      DoubleEntryLedger.MockRepo
      |> expect(:update, 5, fn changeset ->
        # simulate a conflict when adding the transaction
        raise Ecto.StaleEntryError, action: :update_transaction, changeset: changeset
      end)
      |> expect(:transaction, 6, fn multi ->
        # the transaction has to be handled by the Repo
        Repo.transaction(multi)
      end)

      assert {:error, %Command{id: id, command_queue_item: %{status: :occ_timeout}}} =
               UpdateTransactionCommandMap.process(update_command, DoubleEntryLedger.MockRepo)

      assert %Command{
               command_queue_item: %{status: :occ_timeout, occ_retry_count: 5, errors: errors},
               transaction: nil
             } =
               CommandStore.get_by_id(id) |> Repo.preload(:transaction)

      assert length(errors) == 5
      assert [%{"message" => "OCC conflict: Max number of 5 retries reached"} | _] = errors
    end
  end

  # Entry errors reach the caller on the payload entry at the same position:
  # the transaction's entry changesets must follow the payload's order, not
  # the order the stored entries load in.
  describe "process/2 entry errors on the payload" do
    setup [:create_instance, :create_accounts]

    # Every fixture account has a negative limit of 0. a1 is funded with 100,
    # then holds 50 for a3; raising the hold to 150 takes only a1 below zero,
    # and the transaction stays balanced, so only a1's entry has an error.
    test "an error on a reordered entry lands on that payload entry",
         %{accounts: [a1, a2, a3, _]} = ctx do
      {:ok, _transaction, _command} =
        CreateTransactionCommandMap.process(
          transaction_map(ctx, :create_transaction, "fund-1", :posted, [{a1, 100}, {a2, 100}])
        )

      {:ok, _transaction, _command} =
        CreateTransactionCommandMap.process(
          transaction_map(ctx, :create_transaction, "tx-1", :pending, [{a1, -50}, {a3, 50}])
        )

      assert {:error, %Changeset{} = changeset} =
               UpdateTransactionCommandMap.process(
                 transaction_map(ctx, :update_transaction, "tx-1", :pending, [
                   {a3, 150},
                   {a1, -150}
                 ])
               )

      assert %{payload: %{entries: [a3_errors, a1_errors]}} = error_messages(changeset)
      assert a3_errors == %{}
      assert "amount can't be negative" in a1_errors.amount
    end

    test "a moved entry's error lands on the moved payload entry",
         %{accounts: [a1, a2, a3, _]} = ctx do
      {:ok, _transaction, _command} =
        CreateTransactionCommandMap.process(
          transaction_map(ctx, :create_transaction, "tx-1", :pending, [{a1, 100}, {a2, 100}])
        )

      assert {:error, %Changeset{} = changeset} =
               UpdateTransactionCommandMap.process(
                 transaction_map(ctx, :update_transaction, "tx-1", :pending, [
                   {a2, 100},
                   {a3, 100}
                 ])
               )

      assert %{payload: %{entries: [a2_errors, a3_errors]}} = error_messages(changeset)
      assert a2_errors == %{}
      assert a3_errors == %{account_id: ["cannot change the account of an entry"]}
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

    test "an update of a transaction posted during its first attempt is rejected for its state",
         ctx do
      %{command: create_command} = new_create_transaction_command(ctx, :pending)
      {:ok, transaction, _command} = CreateTransactionCommand.process(create_command)
      winner = update_transaction_command_map(ctx, create_command, :posted)
      loser = update_transaction_command_map(ctx, create_command, :posted)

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
        {:ok, _transaction, _command} = UpdateTransactionCommandMap.process(winner)
        Repo.transaction(multi)
      end)
      |> stub(:update, &Repo.update/1)

      assert {:error, %Changeset{} = changeset} =
               UpdateTransactionCommandMap.process(loser, DoubleEntryLedger.MockRepo)

      assert %{payload: %{status: ["cannot update when in :posted state"]}} =
               error_messages(changeset)

      # Posted once, by the other writer, for the 50 the fixture update carries.
      assert return_posted_balances(ctx) == [50, 50]
      assert return_pending_balances(ctx) == [0, 0]
    end
  end

  # A posted or archived transaction is final. An update of one is rejected
  # like any other invalid update on this path: the caller gets the
  # transaction's status error on the payload, and nothing is saved.
  describe "process/2 on a finalized transaction" do
    setup [:create_instance, :create_accounts]

    test "posting a transaction created as posted is rejected", ctx do
      %{command: create_command} = new_create_transaction_command(ctx, :posted)
      {:ok, _transaction, _command} = CreateTransactionCommand.process(create_command)
      balances = balances(ctx)
      post_again = update_transaction_command_map(ctx, create_command, :posted)

      assert {:error, %Changeset{} = changeset} = UpdateTransactionCommandMap.process(post_again)

      assert %{payload: %{status: ["cannot update when in :posted state"]}} =
               error_messages(changeset)

      assert saved_command_count(post_again) == 0
      assert key_count(ctx, post_again) == 0
      assert balances(ctx) == balances
    end

    test "posting a transaction already posted is rejected", ctx do
      %{command: create_command} = new_create_transaction_command(ctx, :pending)
      {:ok, _transaction, _command} = CreateTransactionCommand.process(create_command)

      {:ok, _transaction, _command} =
        UpdateTransactionCommandMap.process(
          update_transaction_command_map(ctx, create_command, :posted)
        )

      balances = balances(ctx)
      post_again = update_transaction_command_map(ctx, create_command, :posted)

      assert {:error, %Changeset{} = changeset} = UpdateTransactionCommandMap.process(post_again)

      assert %{payload: %{status: ["cannot update when in :posted state"]}} =
               error_messages(changeset)

      assert saved_command_count(post_again) == 0
      assert key_count(ctx, post_again) == 0
      assert balances(ctx) == balances
    end

    test "posting an archived transaction is rejected", ctx do
      %{command: create_command} = new_create_transaction_command(ctx, :pending)
      {:ok, _transaction, _command} = CreateTransactionCommand.process(create_command)

      {:ok, _transaction, _command} =
        UpdateTransactionCommandMap.process(
          update_transaction_command_map(ctx, create_command, :archived)
        )

      balances = balances(ctx)
      post = update_transaction_command_map(ctx, create_command, :posted)

      assert {:error, %Changeset{} = changeset} = UpdateTransactionCommandMap.process(post)

      assert %{payload: %{status: ["cannot update when in :archived state"]}} =
               error_messages(changeset)

      assert saved_command_count(post) == 0
      assert key_count(ctx, post) == 0
      assert balances(ctx) == balances
    end
  end

  # Posted, pending and available balances of the first two accounts.
  defp balances(ctx) do
    {return_posted_balances(ctx), return_pending_balances(ctx), return_available_balances(ctx)}
  end

  # Commands stored for the update with this command map's `update_idempk`.
  defp saved_command_count(%TransactionCommandMapSchema{update_idempk: update_idempk}) do
    Repo.aggregate(
      from(c in Command, where: fragment("command_map->>'update_idempk' = ?", ^update_idempk)),
      :count
    )
  end

  defp key_count(%{instance: %{id: instance_id}}, command_map) do
    key_hash =
      instance_id
      |> IdempotencyKey.changeset(command_map)
      |> Changeset.fetch_change!(:key_hash)

    Repo.aggregate(
      from(k in IdempotencyKey, where: k.instance_id == ^instance_id and k.key_hash == ^key_hash),
      :count
    )
  end

  # A create or update of transaction `source_idempk`, with `{account,
  # amount}` entries in the given order.
  defp transaction_map(%{instance: %{address: address}}, action, source_idempk, status, entries) do
    %TransactionCommandMapSchema{
      action: action,
      instance_address: address,
      source: "entry-errors",
      source_idempk: source_idempk,
      update_idempk: update_idempk(action),
      payload: %DoubleEntryLedger.Command.TransactionData{
        status: status,
        entries:
          Enum.map(entries, fn {account, amount} ->
            %{account_address: account.address, amount: amount, currency: "EUR"}
          end)
      }
    }
  end

  defp update_idempk(:create_transaction), do: nil
  defp update_idempk(:update_transaction), do: "edit-1"

  defp error_messages(changeset) do
    Changeset.traverse_errors(changeset, fn {message, _opts} -> message end)
  end

  # Entries naming accounts that do not exist, so
  # `TransactionCommandTransformer.transaction_data_to_transaction_map/2` returns
  # `{:error, :no_accounts_found}` and the module's transaction-map error handler runs.
  defp command_map_with_unknown_accounts(%{instance: %{address: address}}, action) do
    %TransactionCommandMapSchema{
      action: action,
      instance_address: address,
      source: "unknown-accounts",
      source_idempk: Ecto.UUID.generate(),
      update_idempk: Ecto.UUID.generate(),
      payload: %DoubleEntryLedger.Command.TransactionData{
        status: :posted,
        entries: [
          %{account_address: "does:not:exist:1", amount: 50, currency: "EUR"},
          %{account_address: "does:not:exist:2", amount: 50, currency: "EUR"}
        ]
      }
    }
  end
end
