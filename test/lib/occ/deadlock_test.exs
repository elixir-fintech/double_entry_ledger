defmodule DoubleEntryLedger.Occ.DeadlockTest do
  @moduledoc """
  Writers that lock the same accounts in different orders must not deadlock.

  A deadlock needs two writers that each hold one of two rows and wait for the
  other's. PostgreSQL breaks the cycle after `deadlock_timeout` by aborting
  one of them with `40P01 deadlock_detected`; which one is not up to us.

  To reach that interleaving every time, the first writer pauses right after
  its first account UPDATE (a repo telemetry handler, which runs in the
  writer's own process, waits there), so it holds exactly the account it
  locked first. The second writer then starts on the same two accounts in the
  opposite order, and the first is resumed once the second is blocked.

  Which account the paused writer must hold depends on the second writer:

    * A sync create locks in payload order, so it lists the two accounts the
      other way round.
    * A sync update locks in the order its transaction's entries are
      preloaded (`Transaction` has no `preload_order`), so the paused writer
      holds the account of the entry the preload returns last.
    * A batch updates its accounts in one statement whose plan (a hash join
      over a sequential scan of `accounts`) visits rows in physical order
      (`ctid`); for the row the paused writer changed, it is the old version
      the scan meets. So the paused writer holds the account the scan reaches
      last, and the batch locks the other one before it waits.

  Once every writer locks in id order, a paused library writer already holds
  all its accounts, so the two writers no longer interleave and the tests
  above cannot tell whether the second writer takes its own locks in order.
  The last two tests pin that for the batch and the update: a raw probe plays
  a writer that locks in id order and holds only the lower account; the
  writer under test then starts, and the probe goes on to lock the higher
  one. A writer under test that takes the higher account first closes a
  cycle. Of the two accounts, a scan meets the higher id first, and the pending
  transaction lists them in that order, so without its own ordered lock the
  batch (by physical order, under a hash-join plan the test fixes) and the
  update (by preload order) do.

  The paused writer waits on its own process, not on a lock, so any session
  waiting on a lock is the second writer: the tests wait for one with the
  pattern `"%"`. A narrower pattern would miss the batch, whose `accounts` CTE
  lies beyond the 1024 bytes of query text `pg_stat_activity` keeps.

  Both writers run on connections of their own outside the sandbox, on a
  committed ledger (`CommittedLedgerFixtures`).
  """
  use DoubleEntryLedger.RepoCase, async: false

  import DoubleEntryLedger.{CommandFixtures, CommittedLedgerFixtures}

  import DoubleEntryLedger.LeaseFixtures,
    only: [probe_connection: 0, commit_probe: 1, rollback_probe: 1]

  alias DoubleEntryLedger.{Account, BatchProcessor, Command, Transaction}
  alias DoubleEntryLedger.Command.TransactionData
  alias DoubleEntryLedger.Stores.CommandStore

  alias DoubleEntryLedger.Workers.CommandWorker.{
    CreateTransactionCommandMap,
    UpdateTransactionCommandMap
  }

  alias Ecto.Adapters.SQL.Sandbox

  @moduletag :capture_log

  @prefix DoubleEntryLedger.Config.schema_prefix()
  @account_update ~s(UPDATE "#{@prefix}"."accounts")
  @pause_key :deadlock_test_pause_after_account_update

  setup do
    handler_id = "deadlock-test-#{inspect(make_ref())}"

    :telemetry.attach(
      handler_id,
      [:double_entry_ledger, :repo, :query],
      &__MODULE__.pause_after_account_update/4,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  test "two sync creates listing the same accounts in opposite order both apply" do
    %{accounts: [a1, a2, _, _]} = ctx = committed_ledger()

    first =
      paused_after_first_account_update(fn ->
        CreateTransactionCommandMap.process(command_map(ctx, "first", [a1, a2]))
      end)

    second =
      run_unboxed(fn ->
        rescued(fn ->
          CreateTransactionCommandMap.process(command_map(ctx, "second", [a2, a1]))
        end)
      end)

    assert :ok = await_blocked_query("%")
    resume(first)

    assert {:ok, _transaction, _command} = Task.await(first, 15_000)
    assert {:ok, _transaction, _command} = Task.await(second, 15_000)
    assert balances([a1, a2]) == [{200, 0, 200}, {200, 0, 200}]
  end

  test "a sync create and a batch on the same accounts both apply" do
    %{accounts: [a1, a2, _, _]} = ctx = committed_ledger()
    [scanned_first, scanned_last] = in_physical_order([a1, a2])
    batched = stored_command(ctx, "batched", [a1, a2])

    first =
      paused_after_first_account_update(fn ->
        CreateTransactionCommandMap.process(
          command_map(ctx, "first", [scanned_last, scanned_first])
        )
      end)

    batch = run_unboxed(fn -> rescued(fn -> BatchProcessor.run_batch([batched]) end) end)

    assert :ok = await_blocked_query("%")
    resume(first)

    assert {:ok, _transaction, _command} = Task.await(first, 15_000)
    assert {:ok, %{successes: [_success], failures: []}} = Task.await(batch, 15_000)
    assert balances([a1, a2]) == [{200, 0, 200}, {200, 0, 200}]
  end

  test "a sync create and a sync update on the same accounts both apply" do
    %{accounts: [a1, a2, _, _]} = ctx = committed_ledger()
    %{transaction: transaction, create: create} = committed_pending_transaction(ctx)
    [updated_first, updated_last] = accounts_in_preload_order(transaction)
    update = update_transaction_command_map(ctx, %{command_map: create}, :posted)

    first =
      paused_after_first_account_update(fn ->
        CreateTransactionCommandMap.process(
          command_map(ctx, "first", [updated_last, updated_first])
        )
      end)

    second = run_unboxed(fn -> rescued(fn -> UpdateTransactionCommandMap.process(update) end) end)

    assert :ok = await_blocked_query("%")
    resume(first)

    assert {:ok, _transaction, _command} = Task.await(first, 15_000)
    assert {:ok, _transaction, _command} = Task.await(second, 15_000)
    assert balances([a1, a2]) == [{150, 0, 150}, {150, 0, 150}]
  end

  test "a batch locks its accounts in id order behind a writer holding the lower one" do
    ctx = committed_ledger()
    %{higher: higher, lower: lower} = committed_pair_higher_id_first(ctx)
    assert in_physical_order([lower, higher]) == [higher, lower]
    batched = stored_command(ctx, "batched", [higher, lower])

    probe = probe_connection()
    hold_account_lock(probe, lower)

    batch =
      run_unboxed(fn ->
        rescued(fn -> with_physical_order_plan(fn -> BatchProcessor.run_batch([batched]) end) end)
      end)

    assert :ok = await_blocked_query("%")
    assert :ok = take_account_lock(probe, higher)
    commit_probe(probe)

    assert {:ok, %{successes: [_success], failures: []}} = Task.await(batch, 15_000)
    assert balances([higher, lower]) == [{100, 0, 100}, {100, 0, 100}]
  end

  test "a sync update locks its accounts in id order behind a writer holding the lower one" do
    ctx = committed_ledger()
    %{higher: higher, lower: lower} = pair = committed_pair_higher_id_first(ctx)
    %{transaction: transaction, create: create} = committed_pending_transaction(ctx, pair)
    assert accounts_in_preload_order(transaction) |> Enum.map(& &1.id) == [higher.id, lower.id]
    update = %{create | action: :update_transaction, update_idempk: "post", payload: post()}

    probe = probe_connection()
    hold_account_lock(probe, lower)

    second = run_unboxed(fn -> rescued(fn -> UpdateTransactionCommandMap.process(update) end) end)

    assert :ok = await_blocked_query("%")
    assert :ok = take_account_lock(probe, higher)
    commit_probe(probe)

    assert {:ok, _transaction, _command} = Task.await(second, 15_000)
    assert balances([higher, lower]) == [{100, 0, 100}, {100, 0, 100}]
  end

  # Runs `process` on a connection of its own and returns once it has executed
  # its first account UPDATE, paused there inside its transaction until
  # `resume/1`. When the test fails first, the task dies with the test process
  # and its connection rolls back.
  defp paused_after_first_account_update(process) do
    test = self()

    task =
      run_unboxed(fn ->
        Process.put(@pause_key, test)
        rescued(process)
      end)

    pid = task.pid
    assert_receive {:paused, ^pid}, 5_000
    task
  end

  defp resume(task), do: send(task.pid, :resume)

  @doc false
  def pause_after_account_update(_event, _measurements, %{query: query}, _config) do
    maybe_pause(Process.get(@pause_key), query)
  end

  defp maybe_pause(nil, _query), do: :ok

  defp maybe_pause(test, query) do
    if String.starts_with?(query, @account_update) do
      Process.delete(@pause_key)
      send(test, {:paused, self()})

      receive do
        :resume -> :ok
      end
    end
  end

  # Turns a raise into a value, so that a writer aborted by PostgreSQL fails
  # the test's assertion on its result instead of crashing the test process.
  defp rescued(fun) do
    fun.()
  rescue
    error -> {:raised, error}
  end

  # A pending create of 100 on the first two accounts (or on `pair`, higher
  # account first), committed.
  defp committed_pending_transaction(ctx) do
    commit_pending(%{create_transaction_command_map(ctx, :pending) | source_idempk: "pending"})
  end

  defp committed_pending_transaction(ctx, %{higher: higher, lower: lower}) do
    commit_pending(%{
      create_transaction_command_map(ctx, :pending)
      | source_idempk: "pending",
        payload: %{payload([higher, lower]) | status: :pending}
    })
  end

  defp commit_pending(create) do
    Sandbox.unboxed_run(Repo, fn ->
      {:ok, transaction, _command} = CreateTransactionCommandMap.process(create)
      %{transaction: transaction, create: create}
    end)
  end

  # The accounts of the transaction's entries, in the order the update's own
  # preload (`entries: :account`) returns them.
  defp accounts_in_preload_order(%Transaction{} = transaction) do
    transaction
    |> Repo.preload([entries: :account], force: true)
    |> Map.fetch!(:entries)
    |> Enum.map(& &1.account)
  end

  # A debit asset and a credit liability, committed, of which a sequential scan
  # meets the higher id first. Inserting the higher id first usually places it
  # first, but PostgreSQL may put a later row into space freed earlier in the
  # table. So four accounts go in, highest id first, and the pair is two
  # neighbours that did land in that order: one such jump leaves at least one.
  defp committed_pair_higher_id_first(%{instance: instance}) do
    ids = Enum.sort(Enum.map(1..4, fn _ -> Ecto.UUID.generate() end), :desc)
    kinds = Stream.cycle(asset: :debit, liability: :credit)

    accounts =
      Sandbox.unboxed_run(Repo, fn ->
        Enum.map(Enum.zip(ids, kinds), fn {id, {type, normal_balance}} ->
          insert_account(instance, id, type, normal_balance)
        end)
      end)

    pair =
      accounts
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.find(&(in_physical_order(&1) == &1))

    assert [higher, lower] = pair
    %{higher: higher, lower: lower}
  end

  defp insert_account(instance, id, type, normal_balance) do
    %Account{id: id}
    |> Account.changeset(%{
      instance_id: instance.id,
      address: "race:pair:#{System.unique_integer([:positive])}",
      currency: :EUR,
      name: "pair",
      type: type,
      normal_balance: normal_balance
    })
    |> Repo.insert!()
  end

  # The probe plays a writer that locks accounts in id order: it opens a
  # transaction holding `account`'s row lock, and is rolled back and stopped
  # in an `on_exit` (unlinked first, so ExUnit's `:shutdown` of the test
  # process does not take it down before that).
  defp hold_account_lock(probe, account) do
    Process.unlink(probe)

    on_exit(fn ->
      rollback_probe(probe)
      GenServer.stop(probe)
    end)

    Postgrex.query!(probe, "BEGIN", [])
    take_account_lock(probe, account)
  end

  defp take_account_lock(probe, account) do
    %Postgrex.Result{num_rows: 1} =
      Postgrex.query!(
        probe,
        "SELECT id FROM #{@prefix}.accounts WHERE id = $1 FOR NO KEY UPDATE",
        [Ecto.UUID.dump!(account.id)]
      )

    :ok
  end

  defp post, do: %TransactionData{status: :posted, entries: []}

  # Runs `fun` with the batch's account UPDATE planned as a hash join that
  # walks a sequential scan of `accounts`, which visits rows in physical order.
  # Other plans follow the `VALUES` list, which is in id order: a nested loop,
  # or a hash join that walks the list, which the planner picks when the
  # statistics say `accounts` is empty. So the table is analyzed first, with
  # the test's committed accounts in it. Session settings on the task's own
  # connection (`Sandbox.unboxed_run/2` holds one for the whole function),
  # reset before it goes back to the pool.
  defp with_physical_order_plan(fun) do
    Repo.query!("ANALYZE #{@prefix}.accounts")
    Repo.query!("SET enable_nestloop = off")
    Repo.query!("SET enable_mergejoin = off")
    fun.()
  after
    Repo.query!("RESET enable_nestloop")
    Repo.query!("RESET enable_mergejoin")
  end

  # `accounts` in the order a sequential scan of the table meets them.
  defp in_physical_order(accounts) do
    %{rows: rows} =
      Repo.query!(
        "SELECT id FROM #{@prefix}.accounts WHERE id = ANY($1) ORDER BY ctid",
        [Enum.map(accounts, &Ecto.UUID.dump!(&1.id))]
      )

    by_id = Map.new(accounts, &{Ecto.UUID.dump!(&1.id), &1})
    Enum.map(rows, fn [id] -> Map.fetch!(by_id, id) end)
  end

  # A posted create of 100 on `accounts`, in that entry order.
  defp command_map(ctx, source_idempk, accounts) do
    %{
      create_transaction_command_map(ctx, :posted)
      | source_idempk: source_idempk,
        payload: payload(accounts)
    }
  end

  # The same create, enqueued and committed as a command no processor claimed.
  defp stored_command(%{instance: instance}, source_idempk, accounts) do
    Sandbox.unboxed_run(Repo, fn ->
      {:ok, command} =
        CommandStore.create(
          transaction_command_attrs(
            instance_address: instance.address,
            source_idempk: source_idempk,
            payload: payload(accounts)
          )
        )

      Command |> Repo.get!(command.id) |> Repo.preload(:command_queue_item)
    end)
  end

  defp payload(accounts) do
    %TransactionData{
      status: :posted,
      entries: Enum.map(accounts, &%{account_address: &1.address, amount: 100, currency: "EUR"})
    }
  end

  # Posted, pending and available balances, as committed.
  defp balances(accounts) do
    Enum.map(accounts, fn %{id: id} ->
      account = Repo.get!(Account, id)
      {account.posted.amount, account.pending.amount, account.available}
    end)
  end
end
