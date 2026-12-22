defmodule DoubleEntryLedger.Features.Support.Sandbox do
  @moduledoc """
  Per-scenario setup for DoubleEntryLedger's feature tests.

  Starts an Ecto SQL sandbox owner, so every scenario runs inside a
  transaction that is rolled back when the scenario ends. Features are
  not async unless tagged `@async`, so the connection is shared: the
  processes a scenario starts itself — an `InstanceProcessor` and its
  worker tasks, since `start_command_queue: false` in the test config —
  write through the same connection as the steps, the way
  `DoubleEntryLedger.RepoCase` sets up the queue tests. An `@async`
  feature gets a private connection instead.

  Scenarios tagged `@committed_ledger` have several clients write at
  once, which one shared transaction cannot show: their shared
  connection is outside the sandbox, so what a step writes is committed
  and other connections see it. Nothing is rolled back for them. The
  tagged hook deletes the ledger "a ledger instance" creates instead;
  a tagged feature must not commit a ledger at any other address.

  Scenarios that need per-scenario state beyond `:instance` (set by the
  "a ledger instance" step) can merge further keys into the context
  here, the way Edict's feature tests seed their configs.
  """

  use Cucumber.Hooks

  alias DoubleEntryLedger.{CommittedLedgerFixtures, Repo}
  alias Ecto.Adapters.SQL.Sandbox

  # Defined before the global hook, so that its `on_exit` runs after the
  # one that gives the scenario's connection back.
  before_scenario "@committed_ledger", context do
    CommittedLedgerFixtures.delete_ledger_on_exit("cucumber:ledger")

    {:ok, context}
  end

  # Tags are keys of the context, as in any ExUnit test.
  before_scenario context do
    pid =
      Sandbox.start_owner!(Repo,
        shared: not context.async,
        sandbox: not Map.get(context, :committed_ledger, false)
      )

    ExUnit.Callbacks.on_exit(fn -> Sandbox.stop_owner(pid) end)

    {:ok, context}
  end
end
