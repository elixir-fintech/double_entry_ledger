defmodule DoubleEntryLedger.CommittedLedgerFixtures do
  @moduledoc """
  Helpers for tests that commit a ledger OUTSIDE the sandbox, so that several
  real connections can contend for its row locks.

  The sandbox cannot show such races: it runs a test on one connection inside
  one transaction that never commits. Committed rows outlive the sandbox, so
  they are deleted again in an `on_exit`, and the sweep in `test_helper.exs`
  heals a run aborted before that.
  """
  import ExUnit.Assertions, only: [assert: 1, assert_receive: 2]
  import ExUnit.Callbacks, only: [on_exit: 1]
  import DoubleEntryLedger.AccountFixtures, only: [create_accounts: 1]
  import DoubleEntryLedger.InstanceFixtures, only: [instance_fixture: 1]
  import DoubleEntryLedger.LeaseFixtures, only: [probe_connection: 0, rollback_probe: 1]

  alias DoubleEntryLedger.Repo
  alias Ecto.Adapters.SQL.Sandbox

  @prefix DoubleEntryLedger.Config.schema_prefix()

  @doc """
  A fresh `race:` address, with the delete of its ledger registered as an
  `on_exit`. Call it before creating anything: the delete then also runs when
  the set-up fails half-way.
  """
  def committed_ledger_address do
    address = "race:" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    delete_ledger_on_exit(address)
    address
  end

  @doc """
  Registers the delete of the ledger at `address` as an `on_exit`. For a
  ledger whose address is given, such as the one a feature's Background
  creates; the sweep in `test_helper.exs` must know that address too.
  """
  def delete_ledger_on_exit(address) do
    on_exit(fn -> delete_committed_ledger(address) end)
  end

  @doc """
  A ledger with four accounts (`AccountFixtures.create_accounts/1`) at a fresh
  `committed_ledger_address/0`, committed outside the sandbox so that other
  connections see it.
  """
  def committed_ledger do
    address = committed_ledger_address()

    Sandbox.unboxed_run(Repo, fn ->
      create_accounts(%{instance: instance_fixture(address: address)})
    end)
  end

  @doc "Runs `fun` in a task on a real connection of its own, outside the sandbox."
  def run_unboxed(fun) do
    Task.async(fn -> Sandbox.unboxed_run(Repo, fun) end)
  end

  @doc """
  The other writer, as the library: runs `process` (a create returning
  `{:ok, transaction, command}`) on a connection of its own, inside an outer
  transaction left open until `commit_create/1`, so that session holds the row
  locks the create took. Returns the task once the create is done. When the
  test fails first, the task dies with the test process and its connection
  rolls back.
  """
  def create_without_commit(process) do
    {task, result} = run_without_commit(process)
    assert {:ok, _transaction, _command} = result
    task
  end

  @doc """
  `create_without_commit/1` for an enqueue, which returns `{:ok, command}`.
  Returns the task and the command.
  """
  def enqueue_without_commit(enqueue) do
    {task, result} = run_without_commit(enqueue)
    assert {:ok, command} = result
    {task, command}
  end

  defp run_without_commit(process) do
    test = self()

    task =
      run_unboxed(fn ->
        Repo.transaction(fn ->
          send(test, {:uncommitted, self(), process.()})

          receive do
            :commit -> :ok
          end
        end)
      end)

    pid = task.pid
    assert_receive {:uncommitted, ^pid, result}, 5_000
    {task, result}
  end

  @doc """
  Commits the outer transaction of `create_without_commit/1` or
  `enqueue_without_commit/1`.
  """
  def commit_create(task) do
    send(task.pid, :commit)
    assert {:ok, :ok} = Task.await(task, 5_000)
  end

  @doc """
  The other writer, as raw SQL on `probe` (a `LeaseFixtures.probe_connection/0`):
  posts the transaction and deletes its lookup row in a transaction left open,
  so the probe session holds both row locks. It does not touch the accounts,
  so their versions stay current. Commit with `LeaseFixtures.commit_probe/1`.

  The probe is unlinked and rolled back in an `on_exit`: ExUnit ends the test
  process with `:shutdown`, which would take a linked probe down with it, and
  the explicit rollback releases the locks before the ledger is deleted. After
  the test's own commit it is a no-op.
  """
  def post_without_commit(probe, transaction_id) do
    Process.unlink(probe)

    on_exit(fn ->
      rollback_probe(probe)
      GenServer.stop(probe)
    end)

    dumped = Ecto.UUID.dump!(transaction_id)
    Postgrex.query!(probe, "BEGIN", [])

    %Postgrex.Result{num_rows: 1} =
      Postgrex.query!(
        probe,
        "UPDATE #{@prefix}.transactions SET status = 'posted' WHERE id = $1",
        [dumped]
      )

    %Postgrex.Result{num_rows: 1} =
      Postgrex.query!(
        probe,
        "DELETE FROM #{@prefix}.pending_transaction_lookup WHERE transaction_id = $1",
        [dumped]
      )

    :ok
  end

  @doc """
  Deletes everything of the instances `instances` selects, children first: no
  foreign key to an instance, account, transaction or entry cascades (only
  leases, and queue items from commands), so one leaked child row would make
  a later DELETE raise a foreign key violation.

  `instances` is a parenthesised subquery of instance ids and `params` are its
  parameters. Runs on `conn`, a plain Postgrex connection.
  """
  def delete_ledgers(conn, instances, params) do
    accounts = "(SELECT id FROM #{@prefix}.accounts WHERE instance_id IN #{instances})"
    transactions = "(SELECT id FROM #{@prefix}.transactions WHERE instance_id IN #{instances})"

    Enum.each(
      [
        "pending_transaction_lookup WHERE instance_id IN #{instances}",
        "balance_history_entries WHERE account_id IN #{accounts}",
        "journal_events WHERE instance_id IN #{instances}",
        "entries WHERE transaction_id IN #{transactions}",
        "idempotency_keys WHERE instance_id IN #{instances}",
        "transactions WHERE instance_id IN #{instances}",
        "commands WHERE instance_id IN #{instances}",
        "accounts WHERE instance_id IN #{instances}",
        "instances WHERE id IN #{instances}"
      ],
      &Postgrex.query!(conn, "DELETE FROM #{@prefix}." <> &1, params)
    )
  end

  @doc """
  Polls until a session is waiting for a lock in an UPDATE of `table`: a
  writer has reached its write and is blocked by another session's row lock.
  See `await_blocked_query/2`.
  """
  def await_blocked_update(table),
    do: await_blocked_query(~s(UPDATE "#{@prefix}"."#{table}"%))

  @doc """
  Polls until a session is waiting in the account row locks every account
  writer takes first (`TransactionStoreHelper.lock_accounts/1`, or the locking
  account read of the `:insert_all` path). See `await_blocked_query/2`.
  """
  def await_blocked_account_lock,
    do: await_blocked_query(~s(SELECT %FROM "#{@prefix}"."accounts" AS a0 %FOR NO KEY UPDATE))

  @doc """
  Polls until a session whose query is `LIKE pattern` is waiting for a lock.
  Returns `:ok`, or `:timeout` after about five seconds.

  `Repo` is the sandbox connection, which stays in one transaction, and
  PostgreSQL keeps the first `pg_stat_activity` snapshot a transaction reads
  until it ends. Each poll clears that snapshot first; without it every poll
  would see the sessions as they were at the first one.
  """
  def await_blocked_query(pattern, attempts \\ 250)
  def await_blocked_query(_pattern, 0), do: :timeout

  def await_blocked_query(pattern, attempts) do
    Repo.query!("SELECT pg_stat_clear_snapshot()")

    %{rows: [[blocked]]} =
      Repo.query!(
        """
        SELECT count(*)
        FROM pg_stat_activity
        WHERE datname = current_database()
          AND wait_event_type = 'Lock'
          AND query LIKE $1
        """,
        [pattern]
      )

    if blocked > 0 do
      :ok
    else
      Process.sleep(20)
      await_blocked_query(pattern, attempts - 1)
    end
  end

  defp delete_committed_ledger(address) do
    conn = probe_connection()
    Postgrex.query!(conn, "SET lock_timeout = '5s'", [])
    delete_ledgers(conn, "(SELECT id FROM #{@prefix}.instances WHERE address = $1)", [address])
    GenServer.stop(conn)
    :ok
  end
end
