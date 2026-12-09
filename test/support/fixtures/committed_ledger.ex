defmodule DoubleEntryLedger.CommittedLedgerFixtures do
  @moduledoc """
  Helpers for tests that commit a ledger OUTSIDE the sandbox, so that several
  real connections can contend for its row locks.

  The sandbox cannot show such races: it runs a test on one connection inside
  one transaction that never commits. Committed rows outlive the sandbox, so
  they are deleted again in an `on_exit`, and the sweep in `test_helper.exs`
  heals a run aborted before that.
  """
  import ExUnit.Callbacks, only: [on_exit: 1]
  import DoubleEntryLedger.LeaseFixtures, only: [probe_connection: 0]

  alias DoubleEntryLedger.Repo

  @prefix DoubleEntryLedger.Config.schema_prefix()

  @doc """
  A fresh `race:` address, with the delete of its ledger registered as an
  `on_exit`. Call it before creating anything: the delete then also runs when
  the set-up fails half-way.
  """
  def committed_ledger_address do
    address = "race:" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    on_exit(fn -> delete_committed_ledger(address) end)
    address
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
  Returns `:ok`, or `:timeout` after about five seconds.

  `Repo` is the sandbox connection, which stays in one transaction, and
  PostgreSQL keeps the first `pg_stat_activity` snapshot a transaction reads
  until it ends. Each poll clears that snapshot first; without it every poll
  would see the sessions as they were at the first one.
  """
  def await_blocked_update(table, attempts \\ 250)
  def await_blocked_update(_table, 0), do: :timeout

  def await_blocked_update(table, attempts) do
    Repo.query!("SELECT pg_stat_clear_snapshot()")

    %{rows: [[blocked]]} =
      Repo.query!("""
      SELECT count(*)
      FROM pg_stat_activity
      WHERE datname = current_database()
        AND wait_event_type = 'Lock'
        AND query LIKE 'UPDATE "#{@prefix}"."#{table}"%'
      """)

    if blocked > 0 do
      :ok
    else
      Process.sleep(20)
      await_blocked_update(table, attempts - 1)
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
