defmodule DoubleEntryLedger.Occ.AccountVersionRaceTest do
  @moduledoc """
  Real concurrency for the account version check: a writer whose account
  UPDATE waits on another writer's uncommitted balance change must not
  overwrite it once that commits, but retry on the new balance.

  The check has two implementations, one per insert path:

    * `:legacy` (the default, and always the command-map path): the account
      changeset from `Account.update_balances/2` carries
      `optimistic_lock(:lock_version)`.
    * `:insert_all` (opt-in, queued commands only): `TransactionStoreHelper`
      issues `UPDATE ... WHERE lock_version = old` itself.

  Both writers are the library itself, each on a real connection of its own
  outside the sandbox. The first create runs inside an outer transaction that
  stays open, so its session holds the account row locks the create took; the
  second create then blocks on them in its account UPDATE.
  """
  use DoubleEntryLedger.RepoCase, async: false

  import DoubleEntryLedger.{
    AccountFixtures,
    CommandFixtures,
    CommittedLedgerFixtures,
    InstanceFixtures
  }

  alias DoubleEntryLedger.Account
  alias DoubleEntryLedger.Command.TransactionData
  alias DoubleEntryLedger.Stores.CommandStore

  alias DoubleEntryLedger.Workers.CommandWorker.{
    CreateTransactionCommand,
    CreateTransactionCommandMap
  }

  alias Ecto.Adapters.SQL.Sandbox

  @moduletag :capture_log

  test "a create waiting on another writer's balance change retries on the new balance" do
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

    assert :ok = await_blocked_update("accounts")
    commit_create(first)

    assert {:ok, _transaction, _command} = Task.await(waiting, 15_000)
    assert_received {:occ_retry, "second"}
    refute_received {:occ_retry, _}

    assert balances(ctx) == [{200, 0, 200}, {200, 0, 200}]
    assert lock_versions(ctx) == Enum.map(versions, &(&1 + 2))
  end

  test "on the insert_all path, a queued create waiting on another writer's balance change retries on the new balance" do
    use_insert_path(:insert_all)
    ctx = committed_ledger()
    first_command = stored_create(ctx, "first")
    second_command = stored_create(ctx, "second")
    versions = lock_versions(ctx)
    attach_occ_retry_telemetry()

    first = create_without_commit(fn -> CreateTransactionCommand.process(first_command) end)
    waiting = run_unboxed(fn -> CreateTransactionCommand.process(second_command) end)

    assert :ok = await_blocked_update("accounts")
    commit_create(first)

    assert {:ok, _transaction, _command} = Task.await(waiting, 15_000)
    assert_received {:occ_retry, "second"}
    refute_received {:occ_retry, _}

    assert balances(ctx) == [{200, 0, 200}, {200, 0, 200}]
    assert lock_versions(ctx) == Enum.map(versions, &(&1 + 2))
  end

  # A ledger with four accounts, committed outside the sandbox so that other
  # connections see it.
  defp committed_ledger do
    address = committed_ledger_address()

    Sandbox.unboxed_run(Repo, fn ->
      create_accounts(%{instance: instance_fixture(address: address)})
    end)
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

  defp run_unboxed(fun) do
    Task.async(fn -> Sandbox.unboxed_run(Repo, fun) end)
  end

  # The other writer: a real create (`process`) on a connection of its own,
  # inside an outer transaction left open until `commit_create/1`, so that
  # session holds the row locks of the accounts it changed. Returns once the
  # create is done. When the test fails first, the task dies with the test
  # process and its connection rolls back.
  defp create_without_commit(process) do
    test = self()

    task =
      run_unboxed(fn ->
        Repo.transaction(fn ->
          {:ok, _transaction, _command} = process.()
          send(test, {:created, self()})

          receive do
            :commit -> :ok
          end
        end)
      end)

    assert_receive {:created, pid} when pid == task.pid, 5_000
    task
  end

  defp commit_create(task) do
    send(task.pid, :commit)
    assert {:ok, :ok} = Task.await(task, 5_000)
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
