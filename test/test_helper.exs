ExUnit.start(formatters: [ExUnit.CLIFormatter])
ExUnit.configure(only_failures: true)

# Feature files tagged @wip are executable specifications whose step
# definitions have not been implemented yet. They are compiled only when
# WIP=1 (see `Cucumber.compile_features!/1` below) — an ExUnit exclude
# alone is not enough, because `mix test --only cucumber` includes every
# cucumber test and an include overrides an exclude. With WIP=1 they are
# still excluded from a plain run; `WIP=1 mix test --only wip` runs them
# (each scenario fails on its first undefined step until its steps are
# written — remove the @wip tag as features gain step definitions).
ExUnit.configure(exclude: [:wip])

# Allow running the suite under either insert path. Defaults to
# :legacy; set INSERT_PATH=insert_all to exercise the new path.
case System.get_env("INSERT_PATH") do
  "insert_all" ->
    Application.put_env(:double_entry_ledger, :insert_path, :insert_all)
    # These mock-based tests inject legacy-specific repo call shapes;
    # the insert_all path uses additional Repo.all + Repo.update_all
    # calls which the existing mocks don't cover. Skip under
    # insert_all and rely on the equivalence script for coverage.
    ExUnit.configure(exclude: [:legacy_mock])

  _ ->
    :ok
end

Ecto.Adapters.SQL.Sandbox.mode(DoubleEntryLedger.Repo, :manual)

# `DoubleEntryLedger.LeaseFixtures.committed_lease/3` and
# `finalized_update_race_test.exs` create instances OUTSIDE the sandbox so a
# second connection can contend for a row lock, and delete them in an `on_exit`.
# A run aborted between those two points would otherwise leave rows that every
# later test can see. Sweeping before and after the suite is idempotent and
# self-healing in both directions, so a leak from an aborted run cannot poison
# the next one.
#
# A plain Postgrex connection, not `Repo`: the sandbox is in :manual mode here,
# so `Repo` has no connection checked out, and the delete has to commit anyway.
defmodule DoubleEntryLedger.LeaseProbeSweep do
  @moduledoc false
  @prefix DoubleEntryLedger.Config.schema_prefix()

  def run do
    config = Application.fetch_env!(:double_entry_ledger, DoubleEntryLedger.Repo)

    {:ok, conn} =
      Postgrex.start_link(
        hostname: Keyword.fetch!(config, :hostname),
        username: Keyword.fetch!(config, :username),
        password: Keyword.fetch!(config, :password),
        database: Keyword.fetch!(config, :database),
        port: config |> Keyword.fetch!(:port) |> to_string() |> String.to_integer()
      )

    Postgrex.query!(conn, "SET lock_timeout = '5s'", [])

    # Children first: no foreign key to an instance, account, transaction or
    # entry cascades (only leases, and queue items from commands), so one leaked
    # child row would make a later DELETE raise a foreign key violation HERE, at
    # load time, and the whole suite would fail to start. Lease probes leave only
    # commands; `finalized_update_race_test.exs` leaves a whole `race:` ledger.
    instances =
      "(SELECT id FROM #{@prefix}.instances " <>
        "WHERE address LIKE 'lease:probe:%' OR address LIKE 'race:%')"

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
      &Postgrex.query!(conn, "DELETE FROM #{@prefix}." <> &1, [])
    )

    GenServer.stop(conn)
    :ok
  end
end

DoubleEntryLedger.LeaseProbeSweep.run()
ExUnit.after_suite(fn _results -> DoubleEntryLedger.LeaseProbeSweep.run() end)

Mox.defmock(DoubleEntryLedger.MockRepo, for: DoubleEntryLedger.RepoBehaviour)

Mox.defmock(DoubleEntryLedger.MockCommandWorker,
  for: DoubleEntryLedger.Workers.CommandWorkerBehaviour
)

wip_feature? = fn path ->
  path |> File.read!() |> String.match?(~r/\A\s*(@\S+\s+)*@wip\b/)
end

features =
  case System.get_env("WIP") do
    "1" -> Path.wildcard("test/features/**/*.feature")
    _ -> "test/features/**/*.feature" |> Path.wildcard() |> Enum.reject(wip_feature?)
  end

Cucumber.compile_features!(features: features)
