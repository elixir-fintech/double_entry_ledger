defmodule DoubleEntryLedger.Features.StepDefinitions.QueueCoordinationSteps do
  @moduledoc """
  Step definitions for queue_coordination.feature: the real
  `CommandQueue.Supervisor`, whose monitor discovers ledgers, leases them
  and starts their processors.

  The queue starts with a poll interval of an hour, which outlasts any
  scenario, so the only polls are those "the monitor polls" sends. That step
  returns when the poll's acquisitions are over, so the steps after it can
  tell which ledgers the poll leased, and which it did not, without waiting.

  Commands enqueued before the queue starts wake nobody. `:instance` stays
  the Background's ledger: the other ledgers of a scenario have the same two
  accounts and are kept as `:other_ledgers`, each with its `:instance` and
  its one `:command`.

  "Processing pauses" blocks a processor right after its claim, with its
  lease held (see `DoubleEntryLedger.Features.Support.CommandQueue`). "Those
  ledgers" are the ones the paused processors work, kept as
  `:leased_instance_ids`, and "the third ledger" is the other one.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import DoubleEntryLedger.LeaseFixtures, only: [lease_row: 1, put_queue_config: 1]

  alias DoubleEntryLedger.CommandQueue.InstanceMonitor
  alias DoubleEntryLedger.{CommandQueueLeaseRow, Repo}
  alias DoubleEntryLedger.Features.StepDefinitions.{BatchProcessingSteps, CommandRetriesSteps}
  alias DoubleEntryLedger.Features.Support.CommandQueue
  alias DoubleEntryLedger.Stores.{AccountStore, CommandStore, InstanceStore}

  @poll_interval :timer.hours(1)
  @lease_acquired [:double_entry_ledger, :lease, :acquired]

  step "the command queue is running with a poll interval longer than the scenario", context do
    start_queue()
    context
  end

  step "the command queue starts", context do
    start_queue()
    context
  end

  step "the maximum number of leases per node is {int}", %{args: [max]} = context do
    :ok = put_queue_config(max_leases_per_node: max)
    context
  end

  step "the pending fetch limit is {int}", %{args: [limit]} = context do
    :ok = put_queue_config(pending_fetch_limit: limit)
    context
  end

  step "another ledger instance {string} whose only command has a retry deadline in the future",
       %{args: [address]} = context do
    ledger = ledger_with_command!(address)
    :ok = CommandRetriesSteps.postpone_retry!(ledger.command)
    Map.put(context, :other_ledgers, [ledger])
  end

  step "{int} other ledger instances with one pending command each",
       %{args: [count]} = context do
    ledgers = Enum.map(1..count, &ledger_with_command!("other:#{&1}"))
    Map.put(context, :other_ledgers, ledgers)
  end

  step "processing pauses once a command is claimed", context do
    Map.put(context, :claim_pause, CommandQueue.pause_claims())
  end

  step "the monitor polls", context do
    send(InstanceMonitor, :poll)
    :ok = CommandQueue.settle_monitor()
    context
  end

  step "processing resumes", context do
    :ok = CommandQueue.resume_claims(context.claim_pause, context.paused_pids)
    context
  end

  step "the ledger drains", context do
    :ok = CommandQueue.await_processors_exited()
    context
  end

  # The enqueue is the only thing that can have reached the monitor: its first
  # poll is due an hour after it started.
  step "the command is processed before the next poll", context do
    :ok = CommandQueue.settle_monitor()
    :ok = CommandQueue.await_processors_exited()

    assert :sys.get_state(InstanceMonitor).poll_interval == @poll_interval
    assert command_status(context.command) == :processed
    context
  end

  # The processor finishes here, because the scenario ends soon after: one
  # stopped in the middle of a query takes the shared connection with it.
  step "the node acquires a lease for {string}", %{args: [address]} = context do
    ref = context.telemetry_ref
    instance_id = instance_id!(address)

    assert_received {:telemetry_event, ^ref, @lease_acquired, _, %{instance_id: ^instance_id}}
    assert lease_row(instance_id) != nil
    :ok = CommandQueue.await_processors_exited()
    context
  end

  # The row outlives a release, so a lease acquired and given back shows too.
  step "the node does not acquire a lease for {string}", %{args: [address]} = context do
    ref = context.telemetry_ref
    instance_id = instance_id!(address)

    refute_received {:telemetry_event, ^ref, @lease_acquired, _, %{instance_id: ^instance_id}}
    assert lease_row(instance_id) == nil
    context
  end

  step "the node holds {int} leases", %{args: [count]} = context do
    ref = context.claim_pause

    paused =
      Enum.map(1..count, fn _ ->
        assert_receive {:claim_paused, ^ref, pid, instance_id}, 5_000
        {instance_id, pid}
      end)

    {instance_ids, pids} = Enum.unzip(paused)
    assert_only_leases_held(instance_ids)

    context
    |> Map.put(:leased_instance_ids, instance_ids)
    |> Map.put(:paused_pids, pids)
  end

  step "the node still holds only those {int} leases", %{args: [count]} = context do
    ref = context.claim_pause

    assert length(context.leased_instance_ids) == count
    assert_only_leases_held(context.leased_instance_ids)
    refute_received {:claim_paused, ^ref, _pid, _instance_id}
    assert command_status(third_ledger(context).command) == :pending
    context
  end

  step "those {int} ledgers drain and their leases are released", %{args: [count]} = context do
    :ok = CommandQueue.await_processors_exited()
    ledgers = Enum.filter(context.other_ledgers, &leased?(context, &1))

    assert Enum.map(ledgers, &command_status(&1.command)) == List.duplicate(:processed, count)
    refute nil in Enum.map(ledgers, &lease_row(&1.instance.id).released_at)
    context
  end

  step "the third ledger's command is still pending", context do
    assert command_status(third_ledger(context).command) == :pending
    context
  end

  step "the third ledger's command is processed", context do
    :ok = CommandQueue.await_processors_exited()
    assert command_status(third_ledger(context).command) == :processed
    context
  end

  step "the node acquired the ledger's lease once", context do
    ref = context.telemetry_ref
    instance_id = context.instance.id

    assert_received {:telemetry_event, ^ref, @lease_acquired, _, %{instance_id: ^instance_id}}
    refute_received {:telemetry_event, ^ref, @lease_acquired, _, %{instance_id: ^instance_id}}
    context
  end

  # The monitor reads the interval once, when it starts.
  defp start_queue do
    :ok = put_queue_config(poll_interval: @poll_interval)
    CommandQueue.start_supervisor!()
  end

  defp ledger_with_command!(address) do
    {:ok, instance} = InstanceStore.create(%{address: address})
    {:ok, _} = AccountStore.create(address, %{address: "cash:eur", type: :asset, currency: "EUR"})

    {:ok, _} =
      AccountStore.create(address, %{address: "capital:eur", type: :equity, currency: "EUR"})

    BatchProcessingSteps.enqueue_payments!(%{instance: instance}, "billing", 1)
  end

  # Looks at every lease row, released ones included, so a lease the node
  # acquired beyond these and gave back at once fails it as well.
  defp assert_only_leases_held(instance_ids) do
    rows = Repo.all(CommandQueueLeaseRow)

    assert Enum.sort(Enum.map(rows, & &1.instance_id)) == Enum.sort(instance_ids)
    assert Enum.all?(rows, &(&1.released_at == nil))
  end

  defp third_ledger(context) do
    assert [ledger] = Enum.reject(context.other_ledgers, &leased?(context, &1))
    ledger
  end

  defp leased?(context, ledger), do: ledger.instance.id in context.leased_instance_ids

  defp command_status(command), do: CommandStore.get_by_id(command.id).command_queue_item.status

  defp instance_id!(address) do
    instance = InstanceStore.get_by_address(address)
    assert instance != nil, "no ledger instance #{inspect(address)}"
    instance.id
  end
end
