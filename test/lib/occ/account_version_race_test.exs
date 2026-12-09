defmodule DoubleEntryLedger.Occ.AccountVersionRaceTest do
  @moduledoc """
  Real concurrency for account writers on the single-command paths: a create
  whose accounts another writer holds must wait for it and then apply on the
  new balance, without losing either change.

  Every account writer takes its accounts' row locks in id order before it
  reads them (`TransactionStoreHelper.lock_accounts/1`; on the `:insert_all`
  path the account read itself takes them). The second create therefore waits
  in that lock and then reads the balances the first one committed, so its
  version-checked UPDATE cannot go stale and no OCC retry happens.

  The version checks stay as a backstop: on `:legacy` (the default, and always
  the command-map path) `optimistic_lock(:lock_version)` in
  `Account.update_balances/2`, on `:insert_all` (opt-in, queued commands only)
  `WHERE lock_version = old` in `TransactionStoreHelper`. The batch writer
  reads before its write transaction and still relies on its own check
  (`BatchWriterRaceTest`).

  Both writers are the library itself, each on a real connection of its own
  outside the sandbox. The first create runs inside an outer transaction that
  stays open, so its session holds the account row locks the create took.
  """
  use DoubleEntryLedger.RepoCase, async: false

  import DoubleEntryLedger.{CommandFixtures, CommittedLedgerFixtures}

  alias DoubleEntryLedger.Account
  alias DoubleEntryLedger.Command.TransactionData
  alias DoubleEntryLedger.Stores.CommandStore

  alias DoubleEntryLedger.Workers.CommandWorker.{
    CreateTransactionCommand,
    CreateTransactionCommandMap
  }

  alias Ecto.Adapters.SQL.Sandbox

  @moduletag :capture_log

  test "a create waiting on another writer's balance change applies on the new balance" do
    ctx = committed_ledger()
    versions = lock_versions(ctx)
    attach_occ_retry_telemetry()

    first =
      create_without_commit(fn ->
        CreateTransactionCommandMap.process(command_map(ctx, "first"))
      end)

    waiting =
      run_unboxed(fn ->
        CreateTransactionCommandMap.process(command_map(ctx, "second"))
      end)

    assert :ok = await_blocked_account_lock()
    commit_create(first)

    assert {:ok, _transaction, _command} = Task.await(waiting, 15_000)
    refute_received {:occ_retry, _}

    assert balances(ctx) == [{200, 0, 200}, {200, 0, 200}]
    assert lock_versions(ctx) == Enum.map(versions, &(&1 + 2))
  end

  test "on the insert_all path, a queued create waiting on another writer's balance change applies on the new balance" do
    use_insert_path(:insert_all)
    ctx = committed_ledger()
    first_command = stored_create(ctx, "first")
    second_command = stored_create(ctx, "second")
    versions = lock_versions(ctx)
    attach_occ_retry_telemetry()

    first = create_without_commit(fn -> CreateTransactionCommand.process(first_command) end)
    waiting = run_unboxed(fn -> CreateTransactionCommand.process(second_command) end)

    assert :ok = await_blocked_account_lock()
    commit_create(first)

    assert {:ok, _transaction, _command} = Task.await(waiting, 15_000)
    refute_received {:occ_retry, _}

    assert balances(ctx) == [{200, 0, 200}, {200, 0, 200}]
    assert lock_versions(ctx) == Enum.map(versions, &(&1 + 2))
  end

  # A posted create of 100 on the first two accounts.
  defp command_map(ctx, source_idempk) do
    %{create_transaction_command_map(ctx, :posted) | source_idempk: source_idempk}
  end

  # The same create, enqueued and committed as a command no processor claimed.
  defp stored_create(%{instance: instance} = ctx, source_idempk) do
    %{payload: %TransactionData{} = payload} = command_map(ctx, source_idempk)

    Sandbox.unboxed_run(Repo, fn ->
      {:ok, command} =
        CommandStore.create(
          transaction_command_attrs(
            instance_address: instance.address,
            source_idempk: source_idempk,
            payload: payload
          )
        )

      command
    end)
  end

  # Selects the insert path for this test and restores the previous one after.
  defp use_insert_path(path) do
    previous = Application.get_env(:double_entry_ledger, :insert_path, :legacy)
    Application.put_env(:double_entry_ledger, :insert_path, path)
    on_exit(fn -> Application.put_env(:double_entry_ledger, :insert_path, previous) end)
  end

  defp attach_occ_retry_telemetry do
    handler_id = "account-version-race-#{inspect(make_ref())}"

    :telemetry.attach(
      handler_id,
      [:double_entry_ledger, :occ, :retry],
      &__MODULE__.forward_occ_retry/4,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  def forward_occ_retry(_event, _measurements, %{source_idempk: source_idempk}, test) do
    send(test, {:occ_retry, source_idempk})
  end

  # Posted, pending and available balances of the two accounts the creates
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
