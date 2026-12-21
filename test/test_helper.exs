ExUnit.start(formatters: [ExUnit.CLIFormatter])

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
    # `ExUnit.configure/1` replaces the exclude list, so add to it.
    ExUnit.configure(exclude: [:legacy_mock | ExUnit.configuration()[:exclude]])

  _ ->
    :ok
end

Ecto.Adapters.SQL.Sandbox.mode(DoubleEntryLedger.Repo, :manual)

# `DoubleEntryLedger.LeaseFixtures.committed_lease/3` and
# `DoubleEntryLedger.CommittedLedgerFixtures` create instances OUTSIDE the
# sandbox so a second connection can contend for a row lock, and delete them in
# an `on_exit`. Features tagged `@committed_ledger` do the same with the ledger
# their Background creates, "cucumber:ledger".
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

    # Children first (see `CommittedLedgerFixtures.delete_ledgers/3`): one
    # leaked child row would make a later DELETE raise a foreign key violation
    # HERE, at load time, and the whole suite would fail to start. Lease probes
    # leave only commands; `CommittedLedgerFixtures` and `@committed_ledger`
    # features leave whole ledgers.
    DoubleEntryLedger.CommittedLedgerFixtures.delete_ledgers(
      conn,
      "(SELECT id FROM #{@prefix}.instances " <>
        "WHERE address LIKE 'lease:probe:%' OR address LIKE 'race:%' " <>
        "OR address = 'cucumber:ledger')",
      []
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
