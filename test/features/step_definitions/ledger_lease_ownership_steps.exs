defmodule DoubleEntryLedger.Features.StepDefinitions.LedgerLeaseOwnershipSteps do
  @moduledoc """
  Step definitions for ledger_lease_ownership.feature, on the real `Lease`,
  worker and `InstanceProcessor`.

  "A node" is an owner id (`Lease.owner_id/1`) in this one BEAM: the lease is
  coordinated through PostgreSQL only and tells owners apart by that id and
  the fencing token. A node acquires as `InstanceMonitor` does, emitting the
  acquisition events once `Lease.acquire/4` has returned. A lease expires by
  moving its expiry into the database clock's past.

  `:first_grant` is the grant of the scenario's first owner and `:grant` that
  of its latest one, so after a takeover `:grant` is the new owner's.
  `:lease_row` is the lease row as the latest acquisition left it, or as it
  was right before a renewal; later steps compare the row with it.

  "A processor" holds the first grant. It is held at the point a step names
  by `DoubleEntryLedger.Features.Support.Processor`, and `:paused_pid` is the
  process its claim is paused in. Its renewal "comes due" when the step sends
  the message its timer sends.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import Ecto.Query, only: [from: 2]
  import DoubleEntryLedger.LeaseFixtures

  alias DoubleEntryLedger.CommandQueue.{Lease, Scheduling}
  alias DoubleEntryLedger.{CommandQueueItem, CommandQueueLeaseRow, Repo}
  alias DoubleEntryLedger.Features.Support.{CommandQueue, Processor, Telemetry}
  alias DoubleEntryLedger.Stores.CommandStore
  alias DoubleEntryLedger.Workers.CommandWorker
  alias DoubleEntryLedger.Workers.CommandWorker.CreateTransactionCommand

  # Short, but ten times this, the least time a processor keeps retrying a
  # busy cleanup, is still far longer than the steps hold the row lock.
  @lock_timeout_ms 200

  step "a node acquires the ledger lease", context do
    acquire!(context)
  end

  step "a node holds the ledger lease", context do
    acquire!(context)
  end

  step "another node acquires the ledger lease", context do
    acquire!(context)
  end

  step "another node tries to acquire the same lease", context do
    Map.put(context, :acquisition, try_acquire(context))
  end

  step "the node releases the lease", context do
    assert Lease.release(context.grant, :manual) == :ok
    context
  end

  step "the lease expires without being released", context do
    :ok = expire_lease(context.instance.id)
    assert lease_row(context.instance.id).released_at == nil
    context
  end

  step "the lease is granted", context do
    assert_holds_lease(context.grant)
    context
  end

  step "the second node does not get the lease", context do
    assert context.acquisition == :held
    context
  end

  step "the first node still holds the lease", context do
    assert_holds_lease(context.first_grant)
    context
  end

  step "the fencing token was incremented", context do
    assert context.grant.fencing_token == context.first_grant.fencing_token + 1
    assert lease_row(context.instance.id).fencing_token == context.grant.fencing_token
    context
  end

  step "the fencing token is unchanged", context do
    assert lease_row(context.instance.id).fencing_token == context.lease_row.fencing_token
    context
  end

  step "the ledger lease is unchanged", context do
    assert lease_row(context.instance.id) == context.lease_row
    context
  end

  step "the lease expiry has moved forward", context do
    row = lease_row(context.instance.id)
    assert DateTime.after?(row.expires_at, context.lease_row.expires_at)
    context
  end

  step "the lease is released with reason {string}", %{args: [reason]} = context do
    assert_event(context, "lease released", :reason, String.to_existing_atom(reason))
    assert lease_row(context.instance.id).released_at != nil
    context
  end

  step "a(n) {string} telemetry event is emitted with takeover {atom}",
       %{args: [name, takeover]} = context do
    assert_event(context, name, :takeover, takeover)
    context
  end

  step "a(n) {string} telemetry event is emitted with reason {string}",
       %{args: [name, reason]} = context do
    assert_event(context, name, :reason, String.to_existing_atom(reason))
    context
  end

  step "a(n) {string} telemetry event is emitted with source {string}",
       %{args: [name, source]} = context do
    assert_event(context, name, :source, String.to_existing_atom(source))
    context
  end

  step "the command was claimed by a node whose lease has since expired", context do
    context = context |> acquire!() |> claim!()
    :ok = expire_lease(context.instance.id)
    context
  end

  step "the command was claimed by a node whose lease another node has taken over", context do
    context = context |> acquire!() |> claim!() |> take_over!()
    Map.put(context, :queue_item, queue_item(context.command))
  end

  step "the node claims the command", context do
    claim!(context)
  end

  # Judged on the database clock, as the claim judges it.
  step "the command is due for retry at once", context do
    query =
      from(q in CommandQueueItem,
        where:
          q.command_id == ^context.command.id and
            q.next_retry_after <= fragment("timezone('UTC', clock_timestamp())")
      )

    assert Repo.exists?(query), "the command is not due for retry"
    context
  end

  # What the worker does with a command it has claimed.
  step "the first node tries to complete the command", context do
    error = catch_error(CreateTransactionCommand.process(context.claimed_command))
    Map.put(context, :write_error, error)
  end

  step "the write is refused because the lease is lost", context do
    assert %Lease.LostError{grant: grant} = context.write_error
    assert grant == context.first_grant
    context
  end

  step "the command's queue item is unchanged", context do
    assert queue_item(context.command) == context.queue_item
    context
  end

  step "the new owner processes the command", context do
    assert {:ok, _transaction, _command} =
             CommandWorker.process_command_with_id(context.command.id, context.grant)

    context
  end

  # A larger batch would claim both commands at once under `BATCH=on`.
  step "a processor has claimed the first command", context do
    :ok = put_queue_config(batch_size: 1)
    start_processor!(context)
  end

  # Batching is off because a batch is claimed in the processor itself:
  # paused there, it could not be suspended while its worker finishes.
  step "a processor is between the two commands", context do
    :ok = put_queue_config(batch_enabled: false)
    context = start_processor!(context)

    :ok =
      Processor.suspend_after_command(
        context.processor,
        context.paused_pid,
        context.claim_pause
      )

    assert statuses(context) == [:processed, :pending]
    context
  end

  step "another node has taken over the lease", context do
    take_over!(context)
  end

  step "the processor tries to complete the command", context do
    :ok = CommandQueue.resume_claims(context.claim_pause, [context.paused_pid])
    context
  end

  step "its lease renewal comes due", context do
    context = Map.put(context, :lease_row, lease_row(context.instance.id))
    :ok = Processor.run_renewal(context.processor)
    context
  end

  # It stops on its own, and leaves the new owner's lease as it was.
  step "the processor stops", context do
    await_processor_stopped(context)
    assert_holds_lease(context.grant)
    assert lease_row(context.instance.id) == context.lease_row
    context
  end

  step "the second command is still pending", context do
    assert [_first, second] = context.commands
    assert %{status: :pending, processor_id: nil} = queue_item(second)
    context
  end

  step "an expired lease whose row another connection has locked", context do
    context = acquire!(context)
    :ok = expire_lease(context.instance.id)
    lock_lease_row!(context)
  end

  step "another connection has locked the lease row", context do
    lock_lease_row!(context)
  end

  step "a node tries to acquire the lease", context do
    {elapsed, acquisition} = :timer.tc(fn -> try_acquire(context) end, :millisecond)

    context
    |> Map.put(:acquisition, acquisition)
    |> Map.put(:acquisition_ms, elapsed)
  end

  # The upper bound leaves room for a busy machine; without the timeout the
  # wait would last as long as the lock, which nobody releases here.
  step "the acquisition reports contention", context do
    assert context.acquisition == :busy
    assert context.acquisition_ms in @lock_timeout_ms..(@lock_timeout_ms + 1_000)
    context
  end

  # Waits for the processor to run into the lock, since the status alone would
  # also be `:processing` before it tried.
  step "the command is not completed while the row is locked", context do
    :ok = Processor.await_busy_cleanup(context.processor)
    assert statuses(context) == [:processing]
    context
  end

  step "the lease row lock is released", context do
    :ok = rollback_probe(context.probe)
    context
  end

  # Both claims are the same owner's, so the command came back under the same
  # lease. The processor has stopped when this returns.
  step "the command is claimed a second time", context do
    event = Telemetry.event_named("command claim")
    ref = context.telemetry_ref
    claim = %{id: context.command.id, owner: context.grant.owner_id}
    await_processor_stopped(context)

    assert_received {:telemetry_event, ^ref, ^event, _, first}
    assert_received {:telemetry_event, ^ref, ^event, _, second}
    refute_received {:telemetry_event, ^ref, ^event, _, _}

    assert %{id: first.command_id, owner: first.processor_id} == claim
    assert %{id: second.command_id, owner: second.processor_id} == claim
    context
  end

  defp try_acquire(context) do
    Lease.acquire(context.instance.id, Lease.owner_id("cucumber"))
  end

  defp acquire!(context) do
    assert {:ok, grant, info} = try_acquire(context)
    :ok = Lease.emit_acquisition_events(grant, info)

    context
    |> Map.put_new(:first_grant, grant)
    |> Map.put(:grant, grant)
    |> Map.put(:lease_row, lease_row(context.instance.id))
  end

  defp take_over!(context) do
    :ok = expire_lease(context.instance.id)
    acquire!(context)
  end

  defp claim!(context) do
    assert {:ok, claimed} =
             Scheduling.claim_command_for_processing(context.command.id, context.grant)

    Map.put(context, :claimed_command, claimed)
  end

  # Returns with the processor's first claim committed and paused.
  defp start_processor!(context) do
    context = acquire!(context)
    pause = CommandQueue.pause_claims()
    {processor, monitor} = Processor.start!(context.grant)

    assert_receive {:claim_paused, ^pause, paused_pid, _instance_id}, 5_000
    assert [:processing | later] = statuses(context)
    assert Enum.all?(later, &(&1 == :pending))

    context
    |> Map.put(:processor, processor)
    |> Map.put(:processor_monitor, monitor)
    |> Map.put(:claim_pause, pause)
    |> Map.put(:paused_pid, paused_pid)
  end

  defp await_processor_stopped(context) do
    monitor = context.processor_monitor
    assert_receive {:DOWN, ^monitor, :process, _processor, :normal}, 5_000
  end

  defp lock_lease_row!(context) do
    :ok = put_queue_config(lease_lock_timeout_ms: @lock_timeout_ms)
    probe = probe_connection()
    :ok = hold_lock_on_probe(probe, context.grant)
    Map.put(context, :probe, probe)
  end

  defp assert_holds_lease(grant) do
    query =
      from(l in CommandQueueLeaseRow,
        where:
          l.instance_id == ^grant.instance_id and l.owner_id == ^grant.owner_id and
            l.fencing_token == ^grant.fencing_token and is_nil(l.released_at) and
            l.expires_at > fragment("timezone('UTC', clock_timestamp())")
      )

    assert Repo.exists?(query), "#{grant.owner_id} does not hold the lease"
  end

  defp assert_event(context, name, key, value) do
    event = Telemetry.event_named(name)
    ref = context.telemetry_ref
    assert_receive {:telemetry_event, ^ref, ^event, _, %{^key => ^value}}, 5_000
  end

  defp statuses(context), do: Enum.map(context.commands, &queue_item(&1).status)

  defp queue_item(command), do: CommandStore.get_by_id(command.id).command_queue_item
end
