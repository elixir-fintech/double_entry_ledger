defmodule DoubleEntryLedger.BatchProcessorRunBatchTest do
  @moduledoc """
  Integration tests for `BatchProcessor.run_batch/2` (Step 5 orchestrator).

  These tests cover the orchestrator's responsibilities:

    * Empty input fast-path (no DB activity)
    * Filter unsupported actions, surface as failures
    * Run the transformer to extract entries; transformer errors → failures
    * Preload accounts in one SELECT
    * Call the pure fold (`simulate_batch/2`)
    * Persist successes via the success-CTE writer + failures via the
      failure-UPDATE writer, both inside `Repo.transaction/1`
    * Retry on `Ecto.StaleEntryError` with bounded retries
    * Split-on-exhaustion (skipped — see notes)

  Each test is linear (no `if`/`case`/`cond`/recursion in test code).
  """

  use ExUnit.Case
  use DoubleEntryLedger.RepoCase
  import Mox

  import DoubleEntryLedger.{AccountFixtures, InstanceFixtures, LeaseFixtures}

  alias DoubleEntryLedger.{
    BalanceHistoryEntry,
    BatchProcessor,
    Command,
    CommandQueueItem,
    Entry,
    JournalEvent,
    Repo,
    Transaction
  }

  alias DoubleEntryLedger.Command.{IdempotencyKey, TransactionData}
  alias DoubleEntryLedger.CommandQueue.Scheduling
  alias DoubleEntryLedger.Stores.CommandStore

  import Ecto.Query, only: [from: 2]

  # ── helpers ──────────────────────────────────────────────────────

  defp count(schema), do: Repo.aggregate(schema, :count)

  defp restore_env(key, nil), do: Application.delete_env(:double_entry_ledger, key)
  defp restore_env(key, value), do: Application.put_env(:double_entry_ledger, key, value)

  defp reload_command_with_qi(id) do
    Command
    |> Repo.get!(id)
    |> Repo.preload(:command_queue_item)
  end

  # Build a balanced :create_transaction command on `(a1, a2)` with
  # the requested status. Uses unique idempotency keys so multiple
  # commands can be inserted in the same test.
  defp insert_balanced_command(inst, a1, a2, status, amount \\ 100) do
    insert_balanced_command_with_idempk(
      inst,
      a1,
      a2,
      "idempk-#{System.unique_integer([:positive])}",
      status,
      amount
    )
  end

  # Same as `insert_balanced_command/5` but the caller controls the
  # idempotency key — used by B4 tests to construct same-batch
  # collisions and matching update commands.
  defp insert_balanced_command_with_idempk(inst, a1, a2, source_idempk, status, amount \\ 100) do
    attrs =
      DoubleEntryLedger.CommandFixtures.transaction_command_attrs(
        instance_address: inst.address,
        source: "src",
        source_idempk: source_idempk,
        payload: %TransactionData{
          status: status,
          entries: [
            %{account_address: a1.address, amount: amount, currency: "EUR"},
            %{account_address: a2.address, amount: amount, currency: "EUR"}
          ]
        }
      )

    {:ok, command} = CommandStore.create(attrs)
    reload_command_with_qi(command.id)
  end

  # Insert an :update_transaction command targeting the given
  # source/source_idempk pair (the create's keys, when matching). The
  # update's own update_idempk is generated automatically. Accepts a
  # custom entries list — defaults to the same shape as the create.
  defp insert_update_command(inst, source, source_idempk, status, entries) do
    {:ok, command} =
      DoubleEntryLedger.CommandFixtures.new_update_transaction_command(
        source,
        source_idempk,
        inst.address,
        status,
        entries
      )

    reload_command_with_qi(command.id)
  end

  # Idempotency keys stored for the command.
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

  # Seed a :pending transaction by running `run_batch/2` on a fresh
  # balanced create. Returns `{create_command, transaction_id}` so
  # update tests can target it.
  defp seed_pending_tx(inst, a1, a2, amount \\ 100) do
    create_cmd = insert_balanced_command(inst, a1, a2, :pending, amount)
    {:ok, %{successes: [%{transaction_id: tx_id}]}} = BatchProcessor.run_batch([create_cmd])
    {create_cmd, tx_id}
  end

  # Build a command whose payload references an account address that
  # doesn't exist on the instance — the transformer will reject it
  # with `:no_accounts_found` or `:some_accounts_not_found`.
  defp insert_unknown_account_command(inst) do
    attrs =
      DoubleEntryLedger.CommandFixtures.transaction_command_attrs(
        instance_address: inst.address,
        source: "src",
        source_idempk: "idempk-bad-#{System.unique_integer([:positive])}",
        payload: %TransactionData{
          status: :posted,
          entries: [
            %{account_address: "account:nope_1", amount: 100, currency: "EUR"},
            %{account_address: "account:nope_2", amount: 100, currency: "EUR"}
          ]
        }
      )

    {:ok, command} = CommandStore.create(attrs)
    reload_command_with_qi(command.id)
  end

  # Build a command whose entries WILL be extracted but WILL fail the
  # fold's per-account validation: passing negative amounts on accounts
  # whose `negative_limit: 0` causes `compute_balance_changes/3` to
  # return `{:error, :available, _}`. The result is a failure with
  # reason `{:balance_change_error, :available, _}`.
  defp insert_overdraft_command(inst, a3, a4) do
    attrs =
      DoubleEntryLedger.CommandFixtures.transaction_command_attrs(
        instance_address: inst.address,
        source: "src",
        source_idempk: "idempk-overdraft-#{System.unique_integer([:positive])}",
        payload: %TransactionData{
          status: :posted,
          entries: [
            # a3 is debit-normal, negative_limit: 0 — `amount: -100`
            # triggers the credit-on-asset branch in the transformer,
            # which decreases its balance below zero and fails the fold.
            %{account_address: a3.address, amount: -100, currency: "EUR"},
            %{account_address: a4.address, amount: -100, currency: "EUR"}
          ]
        }
      )

    {:ok, command} = CommandStore.create(attrs)
    reload_command_with_qi(command.id)
  end

  # ── 1. empty input ───────────────────────────────────────────────

  test "empty input returns empty result with no DB activity" do
    tx_before = count(Transaction)
    je_before = count(JournalEvent)
    qi_before = count(CommandQueueItem)

    assert {:ok, %{successes: [], failures: []}} = BatchProcessor.run_batch([])

    assert count(Transaction) == tx_before
    assert count(JournalEvent) == je_before
    assert count(CommandQueueItem) == qi_before
  end

  describe "with persisted instance + accounts" do
    setup [:create_instance, :create_accounts]

    # ── 2. single successful :posted command ──────────────────────

    test "single successful :posted command persists tx, queue marked :processed, accounts updated",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      command = insert_balanced_command(inst, a1, a2, :posted)

      assert {:ok, %{successes: [success], failures: []}} =
               BatchProcessor.run_batch([command])

      assert success.command_id == command.id

      tx = Repo.get!(Transaction, success.transaction_id)
      assert tx.status == :posted
      assert tx.instance_id == inst.id

      [je] = Repo.all(Ecto.Query.from(j in JournalEvent, where: j.command_id == ^command.id))
      assert je.transaction_id == tx.id

      qi = Repo.get!(CommandQueueItem, command.command_queue_item.id)
      assert qi.status == :processed
      assert qi.processing_completed_at != nil

      a1_after = Repo.get!(DoubleEntryLedger.Account, a1.id)
      a2_after = Repo.get!(DoubleEntryLedger.Account, a2.id)
      assert a1_after.posted.amount == 100
      assert a2_after.posted.amount == 100
      assert a1_after.lock_version == 2
      assert a2_after.lock_version == 2
    end

    # ── 3. three successful commands ──────────────────────────────

    test "three successful :posted commands persist three txs, mark three queue rows :processed",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      c1 = insert_balanced_command(inst, a1, a2, :posted, 30)
      c2 = insert_balanced_command(inst, a1, a2, :posted, 40)
      c3 = insert_balanced_command(inst, a1, a2, :posted, 20)

      tx_before = count(Transaction)
      je_before = count(JournalEvent)

      assert {:ok, %{successes: successes, failures: []}} =
               BatchProcessor.run_batch([c1, c2, c3])

      assert length(successes) == 3
      assert count(Transaction) - tx_before == 3
      assert count(JournalEvent) - je_before == 3

      command_ids_returned = Enum.map(successes, & &1.command_id) |> Enum.sort()
      command_ids_input = Enum.map([c1, c2, c3], & &1.id) |> Enum.sort()
      assert command_ids_returned == command_ids_input

      qi_ids = Enum.map([c1, c2, c3], & &1.command_queue_item.id)

      processed_count =
        Repo.aggregate(
          Ecto.Query.from(q in CommandQueueItem,
            where: q.id in ^qi_ids and q.status == :processed
          ),
          :count,
          :id
        )

      assert processed_count == 3

      # Cumulative balances reflect all three commands.
      a1_after = Repo.get!(DoubleEntryLedger.Account, a1.id)
      assert a1_after.posted.amount == 90
      assert a1_after.lock_version == 4
    end

    # ── 4. mixed: one good, one bad-fold (overdraft) ──────────────

    test "two cmds, one fails fold (overdraft): 1 success persisted, 1 failure dead-lettered",
         %{instance: inst, accounts: [a1, a2, a3, a4]} do
      good = insert_balanced_command(inst, a1, a2, :posted)
      bad = insert_overdraft_command(inst, a3, a4)

      retry_count_before = bad.command_queue_item.retry_count

      assert {:ok, %{successes: [success], failures: [failure]}} =
               BatchProcessor.run_batch([good, bad])

      assert success.command_id == good.id
      assert failure.command_id == bad.id

      # Reason carries the field+message from `compute_balance_changes`.
      assert {:balance_change_error, _field, _msg} = failure.reason

      # Good cmd persisted.
      tx = Repo.get!(Transaction, success.transaction_id)
      assert tx.status == :posted

      good_qi = Repo.get!(CommandQueueItem, good.command_queue_item.id)
      assert good_qi.status == :processed

      # Bad cmd: an overdraft is refused again on every retry, so it is
      # dead-lettered at once, as on the single-command path, with its
      # retry_count unchanged and no retry scheduled.
      bad_qi = Repo.get!(CommandQueueItem, bad.command_queue_item.id)
      assert bad_qi.status == :dead_letter
      assert bad_qi.retry_count == retry_count_before
      assert bad_qi.next_retry_after == nil

      # Failure error appended to errors array.
      assert length(bad_qi.errors) == 1
    end

    test "an unbalanced command is dead-lettered at once, as on the single-command path",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      attrs =
        DoubleEntryLedger.CommandFixtures.transaction_command_attrs(
          instance_address: inst.address,
          source: "src",
          source_idempk: "idempk-unbalanced-#{System.unique_integer([:positive])}",
          payload: %TransactionData{
            status: :posted,
            entries: [
              %{account_address: a1.address, amount: 100, currency: "EUR"},
              %{account_address: a2.address, amount: 90, currency: "EUR"}
            ]
          }
        )

      {:ok, command} = CommandStore.create(attrs)
      unbalanced = reload_command_with_qi(command.id)

      assert {:ok, %{successes: [], failures: [failure]}} = BatchProcessor.run_batch([unbalanced])

      assert failure.reason == {:unbalanced}
      qi = Repo.get!(CommandQueueItem, unbalanced.command_queue_item.id)
      assert qi.status == :dead_letter
      assert qi.retry_count == 0
      assert qi.next_retry_after == nil
    end

    test "emits a legacy-equivalent start/stop command span per command, tagged with :batch_size",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      c1 = insert_balanced_command(inst, a1, a2, :posted, 10)
      c2 = insert_balanced_command(inst, a1, a2, :posted, 20)

      start_ref = attach_telemetry([:double_entry_ledger, :command, :process, :start])
      stop_ref = attach_telemetry([:double_entry_ledger, :command, :process, :stop])

      assert {:ok, %{successes: [_, _]}} = BatchProcessor.run_batch([c1, c2])

      # Full span parity: each processed command emits the same :start/:stop
      # pair the single-cmd path does, carrying the legacy span metadata
      # (action/source/instance_id/trace_context) plus a :batch_size tag.
      assert_receive {:telemetry_event, ^start_ref,
                      [:double_entry_ledger, :command, :process, :start], %{system_time: _},
                      %{
                        action: :create_transaction,
                        source: "src",
                        batch_size: 2,
                        telemetry_span_context: _
                      }}

      assert_receive {:telemetry_event, ^stop_ref,
                      [:double_entry_ledger, :command, :process, :stop], %{duration: _},
                      %{
                        action: :create_transaction,
                        source: "src",
                        batch_size: 2,
                        telemetry_span_context: _
                      }}
    end

    test "emits transaction :created telemetry for a successful posted create",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      command = insert_balanced_command(inst, a1, a2, :posted)

      ref = attach_telemetry([:double_entry_ledger, :transaction, :created])

      assert {:ok, %{successes: [success]}} = BatchProcessor.run_batch([command])

      assert_receive {:telemetry_event, ^ref, [:double_entry_ledger, :transaction, :created], _m,
                      %{transaction_id: tx_id, status: :posted}}

      assert tx_id == success.transaction_id
    end

    test "emits transaction :posted telemetry for a successful pending→posted update",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      {create_cmd, tx_id} = seed_pending_tx(inst, a1, a2)

      update_cmd =
        insert_update_command(
          inst,
          create_cmd.command_map.source,
          create_cmd.command_map.source_idempk,
          :posted,
          [
            %{account_address: a1.address, amount: 100, currency: "EUR"},
            %{account_address: a2.address, amount: 100, currency: "EUR"}
          ]
        )

      ref = attach_telemetry([:double_entry_ledger, :transaction, :posted])

      assert {:ok, %{successes: [_]}} = BatchProcessor.run_batch([update_cmd])

      assert_receive {:telemetry_event, ^ref, [:double_entry_ledger, :transaction, :posted], _m,
                      %{transaction_id: ^tx_id}}
    end

    # ── 7. unsupported action ─────────────────────────────────────

    test "command with unsupported action yields {:unsupported_action, action} failure; siblings still process",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      good = insert_balanced_command(inst, a1, a2, :posted)
      bogus = insert_balanced_command(inst, a1, a2, :posted, 50)

      # Mutate the in-memory struct so the orchestrator sees a
      # non-batchable action. The persisted DB row is left alone
      # (it's still :create_transaction in the DB) — the orchestrator
      # only inspects the in-memory struct passed to it. `:create_account`
      # is intentionally not batched (account commands stay on the
      # legacy single-cmd path) so it hits the catch-all clause.
      tampered =
        Map.put(
          bogus,
          :command_map,
          Map.put(bogus.command_map, :action, :create_account)
        )

      assert {:ok, %{successes: [success], failures: [failure]}} =
               BatchProcessor.run_batch([good, tampered])

      assert success.command_id == good.id
      assert failure.command_id == bogus.id
      assert failure.reason == {:unsupported_action, :create_account}

      # Good cmd persisted.
      tx = Repo.get!(Transaction, success.transaction_id)
      assert tx.status == :posted

      good_qi = Repo.get!(CommandQueueItem, good.command_queue_item.id)
      assert good_qi.status == :processed

      # Only a routing bug sends the batch an action it cannot write, and a
      # retry is routed the same way, so the row is dead-lettered at once.
      bogus_qi = Repo.get!(CommandQueueItem, bogus.command_queue_item.id)
      assert bogus_qi.status == :dead_letter
      assert bogus_qi.next_retry_after == nil
      assert length(bogus_qi.errors) == 1
    end

    test "a create with no entries is dead-lettered at once, as on the single-command path",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      command = insert_balanced_command(inst, a1, a2, :posted)

      # Enqueue refuses a create with no entries and a stored one cannot be
      # loaded, so the entries are emptied on the in-memory struct only.
      empty =
        Map.put(
          command,
          :command_map,
          Map.put(
            command.command_map,
            :payload,
            Map.put(command.command_map.payload, :entries, [])
          )
        )

      assert {:ok, %{successes: [], failures: [failure]}} = BatchProcessor.run_batch([empty])

      assert failure.reason == {:transformer_error, :no_entries_provided}
      qi = Repo.get!(CommandQueueItem, command.command_queue_item.id)
      assert qi.status == :dead_letter
      assert qi.retry_count == 0
      assert qi.next_retry_after == nil
    end

    # ── 8. transformer error: unknown account ─────────────────────

    test "command referencing an unknown account yields {:transformer_error, _} failure; siblings still process",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      good = insert_balanced_command(inst, a1, a2, :posted)
      bad = insert_unknown_account_command(inst)

      assert {:ok, %{successes: [success], failures: [failure]}} =
               BatchProcessor.run_batch([good, bad])

      assert success.command_id == good.id
      assert failure.command_id == bad.id
      assert {:transformer_error, reason} = failure.reason
      # AccountStore.get_accounts_by_instance_id returns one of these
      # for an unknown-address lookup.
      assert reason in [:no_accounts_found, :some_accounts_not_found]

      # Good cmd persisted.
      tx = Repo.get!(Transaction, success.transaction_id)
      assert tx.status == :posted

      good_qi = Repo.get!(CommandQueueItem, good.command_queue_item.id)
      assert good_qi.status == :processed

      # Bad cmd: an unmappable payload is dead-lettered at once.
      bad_qi = Repo.get!(CommandQueueItem, bad.command_queue_item.id)
      assert bad_qi.status == :dead_letter
      assert length(bad_qi.errors) == 1
    end

    # ── empty entry-extraction edge: all-fail batch persists nothing ─

    test "all commands fail extraction: no transactions persisted, all queue rows :dead_letter",
         %{instance: inst} do
      bad1 = insert_unknown_account_command(inst)
      bad2 = insert_unknown_account_command(inst)

      tx_before = count(Transaction)
      entry_before = count(Entry)

      assert {:ok, %{successes: [], failures: failures}} =
               BatchProcessor.run_batch([bad1, bad2])

      assert length(failures) == 2

      # No transactions or entries persisted.
      assert count(Transaction) == tx_before
      assert count(Entry) == entry_before

      # Both queue rows are dead-lettered: an unmappable payload is not retried.
      qi1 = Repo.get!(CommandQueueItem, bad1.command_queue_item.id)
      qi2 = Repo.get!(CommandQueueItem, bad2.command_queue_item.id)
      assert qi1.status == :dead_letter
      assert qi2.status == :dead_letter
    end

    # ── B4: update transitions through run_batch ─────────────────────

    test "happy path: update settles a pending tx end-to-end",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      {create_cmd, tx_id} = seed_pending_tx(inst, a1, a2)

      update_cmd =
        insert_update_command(
          inst,
          create_cmd.command_map.source,
          create_cmd.command_map.source_idempk,
          :posted,
          [
            %{account_address: a1.address, amount: 100, currency: "EUR"},
            %{account_address: a2.address, amount: 100, currency: "EUR"}
          ]
        )

      assert {:ok, %{successes: [success], failures: []}} =
               BatchProcessor.run_batch([update_cmd])

      assert success.command_id == update_cmd.id
      assert success.transaction_id == tx_id

      tx = Repo.get!(Transaction, tx_id)
      assert tx.status == :posted
      assert tx.posted_at != nil

      a1_after = Repo.get!(DoubleEntryLedger.Account, a1.id)
      assert a1_after.pending.amount == 0
      assert a1_after.posted.amount == 100

      update_qi = Repo.get!(CommandQueueItem, update_cmd.command_queue_item.id)
      assert update_qi.status == :processed
    end

    test "update with no matching lookup row yields :create_command_not_found",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      update_cmd =
        insert_update_command(
          inst,
          "src",
          "nonexistent-#{System.unique_integer([:positive])}",
          :posted,
          [
            %{account_address: a1.address, amount: 100, currency: "EUR"},
            %{account_address: a2.address, amount: 100, currency: "EUR"}
          ]
        )

      assert {:ok, %{successes: [], failures: [failure]}} =
               BatchProcessor.run_batch([update_cmd])

      assert failure.command_id == update_cmd.id
      assert failure.reason == :create_command_not_found
      assert Repo.get!(CommandQueueItem, update_cmd.command_queue_item.id).status == :dead_letter
    end

    test "update with a lookup whose create command was deleted yields :create_command_not_found",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      {create_cmd, _tx_id} = seed_pending_tx(inst, a1, a2)

      update_cmd =
        insert_update_command(
          inst,
          create_cmd.command_map.source,
          create_cmd.command_map.source_idempk,
          :posted,
          [
            %{account_address: a1.address, amount: 100, currency: "EUR"},
            %{account_address: a2.address, amount: 100, currency: "EUR"}
          ]
        )

      Repo.delete!(create_cmd)

      assert {:ok, %{successes: [], failures: [failure]}} =
               BatchProcessor.run_batch([update_cmd])

      assert failure.command_id == update_cmd.id
      assert failure.reason == :create_command_not_found
      assert Repo.get!(CommandQueueItem, update_cmd.command_queue_item.id).status == :dead_letter
    end

    test "update against a dead-letter create yields :create_command_in_dead_letter",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      {create_cmd, _tx_id} = seed_pending_tx(inst, a1, a2)

      # Simulate the create having ended up in dead_letter post-commit.
      create_cmd.command_queue_item
      |> Ecto.Changeset.change(status: :dead_letter)
      |> Repo.update!()

      update_cmd =
        insert_update_command(
          inst,
          create_cmd.command_map.source,
          create_cmd.command_map.source_idempk,
          :posted,
          [
            %{account_address: a1.address, amount: 100, currency: "EUR"},
            %{account_address: a2.address, amount: 100, currency: "EUR"}
          ]
        )

      assert {:ok, %{successes: [], failures: [failure]}} =
               BatchProcessor.run_batch([update_cmd])

      assert failure.reason == :create_command_in_dead_letter
      assert Repo.get!(CommandQueueItem, update_cmd.command_queue_item.id).status == :dead_letter
    end

    test "update against a non-:processed create yields :create_command_not_processed",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      {create_cmd, _tx_id} = seed_pending_tx(inst, a1, a2)
      create_retry_after = DateTime.add(DateTime.utc_now(), 8, :minute)

      # Simulate corrupted state: lookup exists but qi status got
      # flipped to :failed externally.
      create_cmd.command_queue_item
      |> Ecto.Changeset.change(status: :failed, next_retry_after: create_retry_after)
      |> Repo.update!()

      update_cmd =
        insert_update_command(
          inst,
          create_cmd.command_map.source,
          create_cmd.command_map.source_idempk,
          :posted,
          [
            %{account_address: a1.address, amount: 100, currency: "EUR"},
            %{account_address: a2.address, amount: 100, currency: "EUR"}
          ]
        )

      assert {:ok, %{successes: [], failures: [failure]}} =
               BatchProcessor.run_batch([update_cmd])

      assert failure.reason == :create_command_not_processed

      queue_item = Repo.get!(CommandQueueItem, update_cmd.command_queue_item.id)
      assert queue_item.status == :pending
      assert queue_item.retry_count == update_cmd.command_queue_item.retry_count
      assert queue_item.next_retry_after == create_retry_after
    end

    test "update against a transaction already in :posted yields :transaction_not_pending",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      {create_cmd, tx_id} = seed_pending_tx(inst, a1, a2)

      # Simulate a concurrent direct-API write that flipped the tx.
      Repo.get!(Transaction, tx_id)
      |> Ecto.Changeset.change(status: :posted)
      |> Repo.update!()

      update_cmd =
        insert_update_command(
          inst,
          create_cmd.command_map.source,
          create_cmd.command_map.source_idempk,
          :posted,
          [
            %{account_address: a1.address, amount: 100, currency: "EUR"},
            %{account_address: a2.address, amount: 100, currency: "EUR"}
          ]
        )

      from(queue_item in CommandQueueItem,
        where: queue_item.id == ^update_cmd.command_queue_item.id
      )
      |> Repo.update_all(set: [errors: nil])

      assert {:ok, %{successes: [], failures: [failure]}} =
               BatchProcessor.run_batch([update_cmd])

      assert failure.reason == :transaction_not_pending
      assert [_error] = Repo.get!(CommandQueueItem, update_cmd.command_queue_item.id).errors
    end

    # Posting or archiving deletes the lookup row, so a later update finds
    # none. The transaction still exists and is final: the update is
    # dead-lettered as `:transaction_not_pending`, not as a missing create,
    # and takes no key (as on the single-command path).
    test "update of a posted transaction with no lookup row yields :transaction_not_pending",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      {create_cmd, _tx_id} = seed_pending_tx(inst, a1, a2)
      %{source: source, source_idempk: source_idempk} = create_cmd.command_map

      post_cmd = insert_update_command(inst, source, source_idempk, :posted, [])
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([post_cmd])

      update_cmd = insert_update_command(inst, source, source_idempk, :posted, [])

      assert {:ok, %{successes: [], failures: [failure]}} =
               BatchProcessor.run_batch([update_cmd])

      assert failure.command_id == update_cmd.id
      assert failure.reason == :transaction_not_pending
      assert Repo.get!(CommandQueueItem, update_cmd.command_queue_item.id).status == :dead_letter
      assert key_count(update_cmd) == 0
    end

    test "update of an archived transaction with no lookup row yields :transaction_not_pending",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      {create_cmd, _tx_id} = seed_pending_tx(inst, a1, a2)
      %{source: source, source_idempk: source_idempk} = create_cmd.command_map

      archive_cmd = insert_update_command(inst, source, source_idempk, :archived, [])
      {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([archive_cmd])

      update_cmd = insert_update_command(inst, source, source_idempk, :posted, [])

      assert {:ok, %{successes: [], failures: [failure]}} =
               BatchProcessor.run_batch([update_cmd])

      assert failure.command_id == update_cmd.id
      assert failure.reason == :transaction_not_pending
      assert Repo.get!(CommandQueueItem, update_cmd.command_queue_item.id).status == :dead_letter
      assert key_count(update_cmd) == 0
    end

    test "update with mismatched entry count yields :entry_count_mismatch",
         %{instance: inst, accounts: [a1, a2, _, a4]} do
      {create_cmd, _tx_id} = seed_pending_tx(inst, a1, a2)

      # Three entries — the existing tx has two. (The TransactionData
      # changeset requires >= 2 entries at insert time, so we can't
      # test "too few"; "too many" exercises the same B4 validator.)
      update_cmd =
        insert_update_command(
          inst,
          create_cmd.command_map.source,
          create_cmd.command_map.source_idempk,
          :posted,
          [
            %{account_address: a1.address, amount: 100, currency: "EUR"},
            %{account_address: a2.address, amount: 50, currency: "EUR"},
            %{account_address: a4.address, amount: 50, currency: "EUR"}
          ]
        )

      assert {:ok, %{successes: [], failures: [failure]}} =
               BatchProcessor.run_batch([update_cmd])

      assert failure.reason == :entry_count_mismatch

      # Refused again on every retry, so dead-lettered at once, as on the
      # single-command path.
      assert Repo.get!(CommandQueueItem, update_cmd.command_queue_item.id).status == :dead_letter
    end

    test "update referencing a different account yields :entry_account_mismatch",
         %{instance: inst, accounts: [a1, a2, _, a4]} do
      {create_cmd, _tx_id} = seed_pending_tx(inst, a1, a2)

      # Swap a2 for a4 — a4 is on the instance but not in the existing tx.
      update_cmd =
        insert_update_command(
          inst,
          create_cmd.command_map.source,
          create_cmd.command_map.source_idempk,
          :posted,
          [
            %{account_address: a1.address, amount: 100, currency: "EUR"},
            %{account_address: a4.address, amount: 100, currency: "EUR"}
          ]
        )

      assert {:ok, %{successes: [], failures: [failure]}} =
               BatchProcessor.run_batch([update_cmd])

      assert failure.reason == :entry_account_mismatch

      # Refused again on every retry, so dead-lettered at once, as on the
      # single-command path.
      assert Repo.get!(CommandQueueItem, update_cmd.command_queue_item.id).status == :dead_letter
    end

    test "update flipping an entry's debit/credit type yields :entry_type_changed",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      # Seed normally (a1 debits, a2 credits per insert_balanced_command).
      {create_cmd, _tx_id} = seed_pending_tx(inst, a1, a2)

      # Try to update with NEGATIVE amount on a1 — the transformer flips
      # the entry type to :credit, which doesn't match the existing :debit.
      update_cmd =
        insert_update_command(
          inst,
          create_cmd.command_map.source,
          create_cmd.command_map.source_idempk,
          :posted,
          [
            %{account_address: a1.address, amount: -100, currency: "EUR"},
            %{account_address: a2.address, amount: -100, currency: "EUR"}
          ]
        )

      assert {:ok, %{successes: [], failures: [failure]}} =
               BatchProcessor.run_batch([update_cmd])

      assert failure.reason == :entry_type_changed

      # Refused again on every retry, so dead-lettered at once, as on the
      # single-command path.
      assert Repo.get!(CommandQueueItem, update_cmd.command_queue_item.id).status == :dead_letter
    end

    test "same-batch create+update collision fails the update with :create_pending_in_batch",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      shared_idempk = "shared-#{System.unique_integer([:positive])}"

      # Both commands target the SAME (source, source_idempk).
      create_cmd =
        insert_balanced_command_with_idempk(inst, a1, a2, shared_idempk, :pending)

      update_cmd =
        insert_update_command(
          inst,
          "src",
          shared_idempk,
          :posted,
          [
            %{account_address: a1.address, amount: 100, currency: "EUR"},
            %{account_address: a2.address, amount: 100, currency: "EUR"}
          ]
        )

      assert {:ok, %{successes: [create_success], failures: [failure]}} =
               BatchProcessor.run_batch([create_cmd, update_cmd])

      assert create_success.command_id == create_cmd.id
      assert failure.command_id == update_cmd.id
      assert failure.reason == {:create_pending_in_batch, create_cmd.id}

      # Create persisted normally.
      tx = Repo.get!(Transaction, create_success.transaction_id)
      assert tx.status == :pending

      queue_item = Repo.get!(CommandQueueItem, update_cmd.command_queue_item.id)
      assert queue_item.status == :pending
      assert queue_item.retry_count == update_cmd.command_queue_item.retry_count
      assert DateTime.compare(queue_item.next_retry_after, DateTime.utc_now()) == :gt
    end

    test "two updates on the same target in one batch: first kept, rest :duplicate_update_in_batch",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      {create_cmd, _tx_id} = seed_pending_tx(inst, a1, a2)

      update_payload = [
        %{account_address: a1.address, amount: 100, currency: "EUR"},
        %{account_address: a2.address, amount: 100, currency: "EUR"}
      ]

      update1 =
        insert_update_command(
          inst,
          create_cmd.command_map.source,
          create_cmd.command_map.source_idempk,
          :posted,
          update_payload
        )

      update2 =
        insert_update_command(
          inst,
          create_cmd.command_map.source,
          create_cmd.command_map.source_idempk,
          :posted,
          update_payload
        )

      assert {:ok, %{successes: [success], failures: [failure]}} =
               BatchProcessor.run_batch([update1, update2])

      assert success.command_id == update1.id
      assert failure.command_id == update2.id
      assert failure.reason == {:duplicate_update_in_batch, update1.id}

      queue_item = Repo.get!(CommandQueueItem, update2.command_queue_item.id)
      assert queue_item.status == :pending
      assert queue_item.retry_count == update2.command_queue_item.retry_count
      assert DateTime.compare(queue_item.next_retry_after, DateTime.utc_now()) == :gt
    end

    test "mixed batch [create, update, create] preserves claim order in the BHE snapshot for the update",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      # Seed a pending T1 of 100 on (a1: debit, a2: credit). Its entries
      # will be re-used by the update; we capture the a1-side entry id so
      # we can find the BHE row the update produces.
      {create_t1, t1_id} = seed_pending_tx(inst, a1, a2, 100)

      t1_entry_a1 =
        Repo.one!(
          from(e in Entry,
            where: e.transaction_id == ^t1_id and e.account_id == ^a1.id
          )
        )

      # Interleaved batch — claim order is [create_a, update_t1, create_c].
      # All three touch a1, so the post-update intermediate snapshot
      # diverges between claim order and creates-first reordering.
      create_a = insert_balanced_command(inst, a1, a2, :pending, 7)

      update_t1 =
        insert_update_command(
          inst,
          create_t1.command_map.source,
          create_t1.command_map.source_idempk,
          :posted,
          [
            %{account_address: a1.address, amount: 200, currency: "EUR"},
            %{account_address: a2.address, amount: 200, currency: "EUR"}
          ]
        )

      create_c = insert_balanced_command(inst, a1, a2, :pending, 3)

      assert {:ok, %{successes: [_, _, _], failures: []}} =
               BatchProcessor.run_batch([create_a, update_t1, create_c])

      # Two BHE rows now exist for `(t1_entry_a1.id, a1.id)`: the one
      # written when T1 was seeded, and the one written by update_t1.
      # Order by inserted_at to pull the update's BHE (later timestamp).
      [_seed_bhe, update_bhe] =
        Repo.all(
          from(b in BalanceHistoryEntry,
            where: b.entry_id == ^t1_entry_a1.id and b.account_id == ^a1.id,
            order_by: [asc: b.inserted_at]
          )
        )

      # Claim-order a1.pending.debit evolution:
      #   pre-batch (after seeding T1) ........ 100
      #   after create_a (+7, :pending) ....... 107
      #   after update_t1 (-100 reverse,        7  ← BHE snapshot for the update
      #     +200 posted)
      #   after create_c (+3, :pending) ....... 10
      #
      # If enrichment reordered to creates-first, the update would see
      # 110 first and reverse to 10 — so a snapshot of 10 would mean
      # the regression is back. Assert 7 to lock in claim order.
      assert update_bhe.pending.amount == 7
      assert update_bhe.posted.amount == 200
    end
  end

  # ── retry-path tests via MockRepo ───────────────────────────────────
  #
  # These tests inject `Ecto.StaleEntryError` by bumping account
  # `lock_version` rows out-of-band BEFORE the writer's accounts-UPDATE
  # CTE runs. The writer's row-count check then fails and raises
  # `Ecto.StaleEntryError`, which the orchestrator handles via retry +
  # split.
  #
  # `MockRepo` (Mox-defined for `RepoBehaviour`) is the repo argument
  # passed to `run_batch/2`. Stubs delegate every callback to the real
  # `Repo` by default; the `:all` stub for the account-preload SELECT
  # bumps lock_versions on a per-call counter held in an `Agent`.

  describe "retry path with MockRepo-injected stale lock_version" do
    setup [:create_instance, :create_accounts, :verify_on_exit!]

    # Default-stub MockRepo to delegate every behaviour callback to the
    # real Repo. Per-test overrides install side-effects on `:all` to
    # bump `lock_version` and force `Ecto.StaleEntryError`.
    setup do
      stub(DoubleEntryLedger.MockRepo, :transaction, fn fun ->
        Repo.transaction(fun)
      end)

      stub(DoubleEntryLedger.MockRepo, :all, fn query ->
        Repo.all(query)
      end)

      stub(DoubleEntryLedger.MockRepo, :query!, fn sql, params ->
        Repo.query!(sql, params)
      end)

      :ok
    end

    # Bump `lock_version` on each account in `accounts` by +1 in the
    # DB, *without* going through the standard `update_balances/2`
    # changeset. We just need a row-version mismatch — the rest of the
    # account state is irrelevant for the row-count check.
    defp bump_lock_versions!(accounts) do
      Enum.each(accounts, fn account ->
        account
        |> Ecto.Changeset.change(lock_version: account.lock_version + 1)
        |> Repo.update!()
      end)
    end

    # Install a `MockRepo.all` stub that, on each call, calls the real
    # `Repo.all`, then — for the account preload
    # (`from a in Account, where: a.id in ^ids`), if its call count is
    # < `bump_until` — bumps the `lock_version` of every returned account
    # so the next write path sees a stale row. The Agent persists the
    # counter across retries and across recursive `run_batch/2` calls.
    #
    # The orchestrator's other `repo.all` callsites (the idempotency key
    # read, the update lookups) are passed through uncounted.
    defp stub_all_with_bumps(agent, bump_until) do
      stub(DoubleEntryLedger.MockRepo, :all, fn query ->
        rows = Repo.all(query)
        count_and_bump(query, rows, agent, bump_until)
        rows
      end)
    end

    # Count-or-skip dispatch on the queried schema, via pattern match for
    # the same reason as `maybe_bump/3`.
    defp count_and_bump(
           %Ecto.Query{from: %{source: {_table, DoubleEntryLedger.Account}}},
           accounts,
           agent,
           bump_until
         ) do
      n = Agent.get_and_update(agent, fn c -> {c, c + 1} end)
      maybe_bump(accounts, n, bump_until)
    end

    defp count_and_bump(_query, _rows, _agent, _bump_until), do: :ok

    # Bump-or-skip dispatch via guard — keeps test stub-helpers free
    # of `if`/`case`/`cond`.
    defp maybe_bump(accounts, n, bump_until) when n < bump_until,
      do: bump_lock_versions!(accounts)

    defp maybe_bump(_accounts, _n, _bump_until), do: :ok

    # ── Scenario 0: non-stale DB error is returned, not raised ─────

    test "run_batch/1 resolves the consumer-configured repo at runtime",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      command = insert_balanced_command(inst, a1, a2, :posted)
      original_repo = Application.get_env(:double_entry_ledger, :repo)
      Application.put_env(:double_entry_ledger, :repo, DoubleEntryLedger.MockRepo)

      on_exit(fn -> restore_env(:repo, original_repo) end)

      expect(DoubleEntryLedger.MockRepo, :transaction, fn fun -> Repo.transaction(fun) end)

      assert {:ok, %{successes: [_], failures: []}} = BatchProcessor.run_batch([command])
    end

    test "unexpected DB error from the write is returned as {:error}, not raised",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      command = insert_balanced_command(inst, a1, a2, :posted)

      # Make the success-CTE write raise a non-stale DB error (as a real
      # unique/FK violation would via repo.query!). do_write must convert
      # it into {:error, _} rather than let the batch task crash, so the
      # caller can fall back to per-command processing (plan §8.3).
      stub(DoubleEntryLedger.MockRepo, :query!, fn _sql, _params ->
        raise %Postgrex.Error{message: "simulated unique_violation"}
      end)

      assert {:error, %Postgrex.Error{}} =
               BatchProcessor.run_batch([command], DoubleEntryLedger.MockRepo)
    end

    # ── Scenario 1: stale resolved on first retry ──────────────────

    test "stale on first attempt, resolved on retry: batch succeeds with retry_count=1",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      command = insert_balanced_command(inst, a1, a2, :posted)

      {:ok, agent} = Agent.start(fn -> 0 end)
      on_exit(fn -> Agent.stop(agent) end)

      # Bump only on the first preload call. Retry's preload call will
      # see the post-bump row, so the writer's CTE matches and succeeds.
      stub_all_with_bumps(agent, 1)

      # Capture the [:double_entry_ledger, :batch, :processed] event.
      ref = attach_telemetry([:double_entry_ledger, :batch, :processed])

      assert {:ok, %{successes: [success], failures: []}} =
               BatchProcessor.run_batch([command], DoubleEntryLedger.MockRepo)

      assert success.command_id == command.id

      # Telemetry confirms one retry happened.
      assert_receive {:telemetry_event, ^ref, [:double_entry_ledger, :batch, :processed],
                      %{retry_count: 1, success_count: 1, failure_count: 0}, _meta}

      # DB state reflects the successful retry.
      tx = Repo.get!(Transaction, success.transaction_id)
      assert tx.status == :posted

      qi = Repo.get!(CommandQueueItem, command.command_queue_item.id)
      assert qi.status == :processed

      # Two preload calls expected: initial attempt + one retry.
      assert Agent.get(agent, & &1) == 2
    end

    # ── Scenario 2: persistent stale → retries exhaust → split ─────

    test "persistent stale exhausts retries on a 4-cmd batch: splits, halves succeed",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      max_retries = Application.get_env(:double_entry_ledger, :max_batch_retries, 3)
      # Initial attempt + N retries on the original batch all see stale.
      bump_until = max_retries + 1

      c1 = insert_balanced_command(inst, a1, a2, :posted, 10)
      c2 = insert_balanced_command(inst, a1, a2, :posted, 20)
      c3 = insert_balanced_command(inst, a1, a2, :posted, 30)
      c4 = insert_balanced_command(inst, a1, a2, :posted, 40)

      {:ok, agent} = Agent.start(fn -> 0 end)
      on_exit(fn -> Agent.stop(agent) end)

      stub_all_with_bumps(agent, bump_until)

      tx_before = count(Transaction)

      assert {:ok, %{successes: successes, failures: []}} =
               BatchProcessor.run_batch([c1, c2, c3, c4], DoubleEntryLedger.MockRepo)

      assert length(successes) == 4
      assert count(Transaction) - tx_before == 4

      # The four commands must all be persisted regardless of order.
      command_ids_returned = Enum.map(successes, & &1.command_id) |> Enum.sort()
      command_ids_input = Enum.map([c1, c2, c3, c4], & &1.id) |> Enum.sort()
      assert command_ids_returned == command_ids_input

      # Total preload calls = `bump_until` (failed initial + retries on
      # the 4-cmd batch) + at least 2 more (one per split half). The
      # halves themselves may further split or retry, but the floor is
      # bump_until + 2.
      total_calls = Agent.get(agent, & &1)
      assert total_calls >= bump_until + 2

      qi_ids = Enum.map([c1, c2, c3, c4], & &1.command_queue_item.id)

      processed_count =
        Repo.aggregate(
          Ecto.Query.from(q in CommandQueueItem,
            where: q.id in ^qi_ids and q.status == :processed
          ),
          :count,
          :id
        )

      assert processed_count == 4
    end

    # ── Scenario 3: single cmd, persistent stale, propagates ───────

    test "persistent stale on a single-cmd batch propagates {:error, %Ecto.StaleEntryError{}}",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      max_retries = Application.get_env(:double_entry_ledger, :max_batch_retries, 3)

      command = insert_balanced_command(inst, a1, a2, :posted)

      {:ok, agent} = Agent.start(fn -> 0 end)
      on_exit(fn -> Agent.stop(agent) end)

      # Always bump — every preload sees stale, every write fails,
      # retries exhaust, and split-or-give-up gives up (length 1).
      stub_all_with_bumps(agent, 1_000_000)

      tx_before = count(Transaction)
      entry_before = count(Entry)

      assert {:error, %Ecto.StaleEntryError{}} =
               BatchProcessor.run_batch([command], DoubleEntryLedger.MockRepo)

      # Initial attempt + max_retries retries = max_retries + 1 calls.
      assert Agent.get(agent, & &1) == max_retries + 1

      # No DB rows persisted: every write rolled back.
      assert count(Transaction) == tx_before
      assert count(Entry) == entry_before

      # Queue row still :pending (the initial state) — the failure-UPDATE
      # writer never ran because the success-CTE raised first inside the
      # transaction, rolling back any failures writes.
      qi = Repo.get!(CommandQueueItem, command.command_queue_item.id)
      assert qi.status == :pending
    end
  end

  # ── lease fencing ───────────────────────────────────────────────────
  #
  # A batch claimed under a lease carries its grant on every command;
  # `do_write/4` takes the lease row lock first and refreshes it last, so a
  # batch whose ledger moved to another node writes nothing.

  describe "lease fencing" do
    setup [:create_instance, :create_accounts]

    test "a batch whose lease was lost writes nothing and returns {:error, :lease_lost}",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      command = insert_balanced_command(inst, a1, a2, :posted)
      grant = test_grant(inst.id)
      [claimed] = Scheduling.claim_batch_for_processing([command], grant)
      expire_lease(inst.id)
      _successor = test_grant(inst.id)

      assert {:error, :lease_lost} = BatchProcessor.run_batch([claimed])

      assert count(Transaction) == 0
    end

    # Inherited from the deleted row-fence test: an ownership failure must not
    # be treated as a stale-write conflict, so it is neither retried nor split.
    # Every attempt opens with `lock!/3`, which issues the lease-row UPDATE even
    # when it matches nothing, so the number of lease updates is the number of
    # attempts.
    test "a batch whose lease was lost is attempted exactly once",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      command = insert_balanced_command(inst, a1, a2, :posted)
      grant = test_grant(inst.id)
      [claimed] = Scheduling.claim_batch_for_processing([command], grant)
      expire_lease(inst.id)
      _successor = test_grant(inst.id)
      ref = attach_telemetry([:double_entry_ledger, :repo, :query])

      assert {:error, :lease_lost} = BatchProcessor.run_batch([claimed])

      assert lease_update_count(write_sequence(ref)) == 1
    end

    test "a live grant lets the batch write and touches the lease",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      command = insert_balanced_command(inst, a1, a2, :posted)
      grant = test_grant(inst.id)
      [claimed] = Scheduling.claim_batch_for_processing([command], grant)
      before = lease_row(inst.id)

      assert {:ok, %{successes: [_success], failures: []}} = BatchProcessor.run_batch([claimed])

      assert DateTime.compare(lease_row(inst.id).renewed_at, before.renewed_at) == :gt
    end

    # The lost-lease test above proves the fence is present but not where it
    # sits: `do_write/4` rolls back whatever the order, so it would pass with
    # the lock anywhere. Position is what matters — the lock before every
    # business write, the refresh after all of them, so the expiry is measured
    # at commit rather than at the start of a long batch — and only the
    # statement order can show it, since `lock!/3` and `refresh_locked!/3` run
    # the same owner UPDATE.
    test "the batch locks the lease before its writes and refreshes it after",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      command = insert_balanced_command(inst, a1, a2, :posted)
      grant = test_grant(inst.id)
      [claimed] = Scheduling.claim_batch_for_processing([command], grant)
      ref = attach_telemetry([:double_entry_ledger, :repo, :query])

      assert {:ok, %{successes: [_success], failures: []}} = BatchProcessor.run_batch([claimed])

      sequence = write_sequence(ref)
      assert List.first(sequence) == :lease
      assert List.last(sequence) == :lease
      assert lease_update_count(sequence) == 2
      assert length(sequence) > 2
    end

    # `batch_grant/1` hands the head's `lease_grant` on unexamined, so anything
    # that is neither a grant nor `nil` raises in `lease_lock/2` instead of
    # quietly running the batch unfenced.
    test "a lease_grant that is neither a grant nor nil raises",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      command = insert_balanced_command(inst, a1, a2, :posted)

      assert_raise FunctionClauseError, ~r/lease_lock/, fn ->
        BatchProcessor.run_batch([%{command | lease_grant: "pre-lease-processor-id"}])
      end
    end

    # The head's grant fences the whole write, so every command must carry
    # that same grant: a command holding any other grant would be written
    # under a fence that is not its own.
    test "a batch whose commands carry different grants raises before writing",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      first = insert_balanced_command(inst, a1, a2, :posted)
      second = insert_balanced_command(inst, a1, a2, :posted)
      grant = test_grant(inst.id)

      [claimed_first, claimed_second] =
        Scheduling.claim_batch_for_processing([first, second], grant)

      other_grant = %{grant | owner_id: "another-owner"}

      assert_raise ArgumentError, fn ->
        BatchProcessor.run_batch([claimed_first, %{claimed_second | lease_grant: other_grant}])
      end

      assert count(Transaction) == 0
      assert reload_command_with_qi(first.id).command_queue_item.status == :processing
      assert reload_command_with_qi(second.id).command_queue_item.status == :processing
    end

    test "a command whose grant is for another ledger raises before writing",
         %{instance: inst, accounts: [a1, a2, _, _]} do
      command = insert_balanced_command(inst, a1, a2, :posted)
      other = instance_fixture(address: "other:ledger:address")
      other_grant = test_grant(other.id)

      assert_raise ArgumentError, fn ->
        BatchProcessor.run_batch([%{command | lease_grant: other_grant}])
      end

      assert count(Transaction) == 0
      assert reload_command_with_qi(command.id).command_queue_item.status == :pending
    end

    # Contention, not loss. The lease row is committed by the probe and the
    # sandbox never locks it — nothing here claims through `Repo` — so a second
    # connection can hold it while `do_write/4` opens its transaction.
    test "a batch that cannot take the lease row lock returns {:error, :lease_busy}" do
      put_queue_config(lease_lock_timeout_ms: 200)
      probe = probe_connection()
      grant = committed_lease(probe, "holder", 1)
      command_id = committed_command(probe, grant.instance_id)
      claimed = %{CommandStore.get_by_id(command_id) | lease_grant: grant}
      hold_lock_on_probe(probe, grant)

      assert {:error, :lease_busy} = BatchProcessor.run_batch([claimed])

      assert count(Transaction) == 0
    end
  end
end
