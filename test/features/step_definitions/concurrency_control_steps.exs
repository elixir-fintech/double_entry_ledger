defmodule DoubleEntryLedger.Features.StepDefinitions.ConcurrencyControlSteps do
  @moduledoc """
  Step definitions for concurrency_control.feature: two clients writing to
  one ledger at the same time.

  The feature is tagged `@committed_ledger`, so its steps commit what they
  write (see `DoubleEntryLedger.Features.Support.Sandbox`) and each client
  can have a real connection of its own, through
  `CommittedLedgerFixtures`. Both clients are the library itself.

  "Another client" runs its command inside an outer transaction that stays
  open until "the other client commits", so its session holds the locks the
  command took. It is kept as `:other_client`, the params of its transaction
  as `:other_client_params` and the command it enqueued as
  `:other_client_command`; `:command` stays the scenario's own.

  "I start ..." and "a batch starts ..." run in a task, since they block.
  The task is kept as `:waiting_task` with, as `:await_block`, the function
  that polls PostgreSQL until a session waits for the lock this kind of
  request must wait for. "Waits for the other client" calls it, so that step
  fails when nothing blocks. "The other client commits" also lets the
  waiting request finish and records its result under `:result_key`, the
  context key the shared result steps read.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions

  import DoubleEntryLedger.CommittedLedgerFixtures,
    only: [
      await_blocked_account_lock: 0,
      await_blocked_query: 1,
      commit_create: 1,
      create_without_commit: 1,
      enqueue_without_commit: 1,
      run_unboxed: 1
    ]

  alias DoubleEntryLedger.Apis.CommandApi
  alias DoubleEntryLedger.{BatchProcessor, Transaction}

  alias DoubleEntryLedger.Features.StepDefinitions.AvailableBalancesSteps
  alias DoubleEntryLedger.Features.Support.Telemetry
  alias DoubleEntryLedger.Stores.{AccountStore, CommandStore}

  step "another client has created a(n) {atom} transaction of {int} {word} between {string} and {string} without committing it",
       %{args: [status, amount, currency, from, to]} = context do
    params = create_params(context, status, amount, currency, from, to)
    client = create_without_commit(fn -> CommandApi.process_from_params(params) end)

    context
    |> Map.put(:other_client, client)
    |> Map.put(:other_client_params, params)
  end

  step "another client has posted the pending transaction without committing it", context do
    params = AvailableBalancesSteps.update_params(context, %{"status" => :posted})
    client = create_without_commit(fn -> CommandApi.process_from_params(params) end)
    Map.put(context, :other_client, client)
  end

  step "another client has enqueued a command without committing it", context do
    params = enqueue_params(context)
    {client, command} = enqueue_without_commit(fn -> CommandApi.create_from_params(params) end)

    context
    |> Map.put(:other_client, client)
    |> Map.put(:other_client_command, command)
  end

  step "I start creating a(n) {atom} transaction of {int} {word} between {string} and {string}",
       %{args: [status, amount, currency, from, to]} = context do
    params = create_params(context, status, amount, currency, from, to)

    start_request(context, :transaction_result, &await_blocked_account_lock/0, fn ->
      CommandApi.process_from_params(params)
    end)
  end

  # A create takes its idempotency key before it locks any account, so the
  # second one waits for the other client's uncommitted key.
  step "I start creating the same transaction", context do
    params = context.other_client_params

    start_request(context, :transaction_result, &await_blocked_idempotency_key/0, fn ->
      CommandApi.process_from_params(params)
    end)
  end

  step "I start posting the pending transaction", context do
    params = AvailableBalancesSteps.update_params(context, %{"status" => :posted})

    start_request(context, :transaction_update_result, &await_blocked_account_lock/0, fn ->
      CommandApi.process_from_params(params)
    end)
  end

  step "I start enqueuing a command", context do
    params = enqueue_params(context)

    start_request(context, :enqueue_result, &await_blocked_enqueue_lock/0, fn ->
      CommandApi.create_from_params(params)
    end)
  end

  step "a batch starts processing the command", context do
    command = CommandStore.get_by_id(context.command.id)

    start_request(context, :batch_result, &await_blocked_account_lock/0, fn ->
      BatchProcessor.run_batch([command])
    end)
  end

  step "my request waits for the other client", context do
    assert context.await_block.() == :ok
    context
  end

  step "the batch waits for the other client", context do
    assert context.await_block.() == :ok
    context
  end

  step "the other client commits", context do
    commit_create(context.other_client)
    Map.put(context, context.result_key, Task.await(context.waiting_task, 15_000))
  end

  step "my transaction is accepted", context do
    assert {:ok, %Transaction{status: :posted}, _command} = context.transaction_result
    context
  end

  step "the batch was retried {int} time(s)", %{args: [count]} = context do
    event = Telemetry.event_named("batch processed")
    ref = context.telemetry_ref

    assert_received {:telemetry_event, ^ref, ^event, %{retry_count: ^count}, _metadata}
    refute_received {:telemetry_event, ^ref, ^event, _measurements, _metadata}
    context
  end

  step "the account {string} has lock version {int}", %{args: [address, expected]} = context do
    account = AccountStore.get_by_address(context.instance.address, address)
    assert account != nil, "no account named #{inspect(address)}"
    assert account.lock_version == expected
    context
  end

  step "serialized enqueue is enabled", context do
    original = Application.get_env(:double_entry_ledger, :serialize_enqueue, false)
    Application.put_env(:double_entry_ledger, :serialize_enqueue, true)

    ExUnit.Callbacks.on_exit(fn ->
      Application.put_env(:double_entry_ledger, :serialize_enqueue, original)
    end)

    context
  end

  step "the other client's command has the lower queue position", context do
    assert {:ok, command} = context.enqueue_result
    assert queue_position(context.other_client_command) < queue_position(command)
    context
  end

  defp start_request(context, result_key, await_block, request) do
    context
    |> Map.put(:waiting_task, run_unboxed(request))
    |> Map.put(:await_block, await_block)
    |> Map.put(:result_key, result_key)
  end

  defp await_blocked_idempotency_key,
    do: await_blocked_query(~s(INSERT INTO %"idempotency_keys"%))

  defp await_blocked_enqueue_lock, do: await_blocked_query("SELECT pg_advisory_xact_lock%")

  # Which command is enqueued does not matter to the scenario.
  defp enqueue_params(context),
    do: create_params(context, :posted, 10_000, "EUR", "cash:eur", "capital:eur")

  # Every call has a fresh idempotency key, so only "the same transaction"
  # repeats the other client's.
  defp create_params(context, status, amount, currency, from, to) do
    %{
      "action" => "create_transaction",
      "instance_address" => context.instance.address,
      "source" => "cucumber",
      "source_idempk" => Ecto.UUID.generate(),
      "payload" => %{
        "status" => status,
        "entries" => [
          %{"account_address" => from, "amount" => amount, "currency" => currency},
          %{"account_address" => to, "amount" => amount, "currency" => currency}
        ]
      }
    }
  end

  # Read back from the database, so only a committed command has one.
  defp queue_position(%{id: id}) do
    assert %{command_queue_item: %{queue_position: position}} = CommandStore.get_by_id(id)
    position
  end
end
