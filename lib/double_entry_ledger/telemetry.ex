defmodule DoubleEntryLedger.Telemetry do
  @moduledoc """
  Telemetry events emitted by DoubleEntryLedger.

  All events use the `[:double_entry_ledger, ...]` prefix. The library emits
  events but does not attach handlers — consumers attach their own handlers
  at application boot.

  ## Event Catalog

  ### Span Events (automatic start/stop/exception with duration)

  | Event prefix | Description |
  |---|---|
  | `[:double_entry_ledger, :command, :process]` | Command processing lifecycle |

  ### Point Events

  | Event | Description |
  |---|---|
  | `[:double_entry_ledger, :command, :enqueue]` | Command persisted to queue |
  | `[:double_entry_ledger, :command, :claim]` | Command claimed by processor |
  | `[:double_entry_ledger, :command, :retry]` | Command scheduled for retry |
  | `[:double_entry_ledger, :command, :dead_letter]` | Command permanently failed |
  | `[:double_entry_ledger, :command, :recovered]` | Stranded `:processing` command recovered |
  | `[:double_entry_ledger, :command, :idempotency_hit]` | Duplicate command detected |
  | `[:double_entry_ledger, :occ, :retry]` | OCC retry attempt |
  | `[:double_entry_ledger, :transaction, :created]` | Transaction created |
  | `[:double_entry_ledger, :transaction, :posted]` | Transaction posted |
  | `[:double_entry_ledger, :transaction, :archived]` | Transaction archived |
  | `[:double_entry_ledger, :account, :created]` | Account created |
  | `[:double_entry_ledger, :account, :updated]` | Account updated |
  | `[:double_entry_ledger, :instance, :created]` | Instance created |
  | `[:double_entry_ledger, :batch, :processed]` | Batch write completed |
  | `[:double_entry_ledger, :instance_processor, :start]` | Instance processor started |
  | `[:double_entry_ledger, :instance_processor, :stop]` | Instance processor stopped |
  | `[:double_entry_ledger, :instance_processor, :cleanup_stalled]` | Processor gave up a ledger it could not clean up |
  | `[:double_entry_ledger, :lease, :acquired]` | Ledger lease acquired (fresh or takeover) |
  | `[:double_entry_ledger, :lease, :renewed]` | Ledger lease renewed by an idle heartbeat |
  | `[:double_entry_ledger, :lease, :lost]` | Owner found its lease taken by another owner |
  | `[:double_entry_ledger, :lease, :released]` | Ledger lease released gracefully |

  ## Phoenix LiveDashboard Integration

  If `telemetry_metrics` is available, call `dashboard_metrics/0` to get a list
  of recommended `Telemetry.Metrics` definitions:

      def metrics do
        MyApp.my_metrics() ++ DoubleEntryLedger.Telemetry.dashboard_metrics()
      end
  """

  @doc """
  Wraps command processing in a telemetry span.

  Emits `[:double_entry_ledger, :command, :process, :start]`,
  `[:double_entry_ledger, :command, :process, :stop]`, and
  `[:double_entry_ledger, :command, :process, :exception]` events.

  ## Parameters

    - `metadata` - Map with `:action`, `:instance_id`, `:source`, `:trace_context`.
      Batch-generated spans also include `:batch_size`.
    - `fun` - Zero-arity function to execute within the span

  ## Returns

    The return value of `fun`.
  """
  @spec command_process_span(map(), (-> result)) :: result when result: any()
  def command_process_span(metadata, fun) do
    :telemetry.span(
      [:double_entry_ledger, :command, :process],
      metadata,
      fn ->
        result = fun.()
        {result, metadata}
      end
    )
  end

  @doc """
  Emits a command enqueue event.

  ## Metadata

    - `:action` - Command action atom
    - `:instance_id` - Ledger instance UUID
    - `:source` - Source system identifier
    - `:trace_context` - Consumer-supplied tracing context (map or nil)
  """
  @spec command_enqueue(map()) :: :ok
  def command_enqueue(metadata) do
    execute([:double_entry_ledger, :command, :enqueue], metadata)
  end

  @doc """
  Emits a command claim event.

  ## Metadata

    - `:command_id` - Command UUID
    - `:instance_id` - Ledger instance UUID
    - `:processor_id` - Processor identifier string
    - `:trace_context` - Consumer-supplied tracing context (map or nil)
  """
  @spec command_claim(map()) :: :ok
  def command_claim(metadata) do
    execute([:double_entry_ledger, :command, :claim], metadata)
  end

  @doc """
  Emits a command retry event.

  ## Metadata

    - `:command_id` - Command UUID
    - `:instance_id` - Ledger instance UUID
    - `:status` - Status being set (`:failed`, `:occ_timeout`)
    - `:retry_count` - Current retry count
    - `:trace_context` - Consumer-supplied tracing context (map or nil)
  """
  @spec command_retry(map()) :: :ok
  def command_retry(metadata) do
    execute([:double_entry_ledger, :command, :retry], metadata)
  end

  @doc """
  Emits a command dead letter event.

  ## Metadata

    - `:command_id` - Command UUID
    - `:instance_id` - Ledger instance UUID
    - `:error` - Failure class: the persisted error message's text before its
      first `": "`. The full message is not in the event; it is on the queue
      row's `errors`.
    - `:trace_context` - Consumer-supplied tracing context (map or nil)
  """
  @spec command_dead_letter(map()) :: :ok
  def command_dead_letter(metadata) do
    execute([:double_entry_ledger, :command, :dead_letter], metadata)
  end

  @doc """
  Emits a command recovery event.

  Emitted by `CommandQueue.Lease.emit_acquisition_events/3` — not by
  `acquire/4`, which rescheduled the row but emits nothing — for a queue row
  left in `:processing` by a vanished owner and routed back through the failure
  path. `CommandQueue.InstanceMonitor` makes that call, from a different
  process than the one that ran the acquisition transaction.
  The resulting retry or dead-letter event is emitted as well, so alert on
  this event to distinguish "commands are being recovered" from "a command
  failed".

  ## Metadata

    - `:command_id` - Command UUID
    - `:instance_id` - Ledger instance UUID
    - `:previous_processor_id` - Processor identifier that held the claim
    - `:trace_context` - Consumer-supplied tracing context (map or nil)
    - `:reason` - `:takeover` (a lease acquisition rescheduled the row)
  """
  @spec command_recovered(map()) :: :ok
  def command_recovered(metadata) do
    execute([:double_entry_ledger, :command, :recovered], metadata)
  end

  @doc """
  Emits a command idempotency hit event.

  ## Metadata

    - `:action` - Command action atom
    - `:instance_id` - Ledger instance UUID
    - `:source` - Source system identifier
    - `:source_idempk` - Idempotency key that was duplicated
    - `:trace_context` - Consumer-supplied tracing context (map or nil)
  """
  @spec command_idempotency_hit(map()) :: :ok
  def command_idempotency_hit(metadata) do
    execute([:double_entry_ledger, :command, :idempotency_hit], metadata)
  end

  @doc """
  Emits a command idempotency hit for `command_map`, whose key was refused
  in `instance_id`. Every path that refuses a duplicate (synchronous, queue
  worker, batch) reports it through here, so the metadata is the same
  whichever path caught it.
  """
  @spec command_idempotency_hit(map(), Ecto.UUID.t() | nil, map() | nil) :: :ok
  def command_idempotency_hit(command_map, instance_id, trace_context) do
    command_idempotency_hit(%{
      action: command_map.action,
      instance_id: instance_id,
      source: command_map.source,
      source_idempk: command_map.source_idempk,
      trace_context: trace_context
    })
  end

  @doc """
  Emits an OCC retry event.

  ## Metadata

    - `:module` - Processor module handling the command
    - `:attempts_remaining` - Retry attempts left
    - `:command_id` - Command UUID (nil on synchronous path)
    - `:instance_id` - Ledger instance UUID
    - `:action` - Command action atom
    - `:source` - Source system identifier
    - `:source_idempk` - Source idempotency key
    - `:trace_context` - Consumer-supplied tracing context (map or nil)
  """
  @spec occ_retry(map()) :: :ok
  def occ_retry(metadata) do
    execute([:double_entry_ledger, :occ, :retry], metadata)
  end

  @doc """
  Emits a transaction created event.

  ## Metadata

    - `:transaction_id` - Transaction UUID
    - `:instance_id` - Ledger instance UUID
    - `:status` - Initial status (`:pending` or `:posted`)
    - `:trace_context` - Consumer-supplied tracing context (map or nil)
  """
  @spec transaction_created(map()) :: :ok
  def transaction_created(metadata) do
    execute([:double_entry_ledger, :transaction, :created], metadata)
  end

  @doc """
  Emits a transaction posted event.

  ## Metadata

    - `:transaction_id` - Transaction UUID
    - `:instance_id` - Ledger instance UUID
    - `:trace_context` - Consumer-supplied tracing context (map or nil)
  """
  @spec transaction_posted(map()) :: :ok
  def transaction_posted(metadata) do
    execute([:double_entry_ledger, :transaction, :posted], metadata)
  end

  @doc """
  Emits a transaction archived event.

  ## Metadata

    - `:transaction_id` - Transaction UUID
    - `:instance_id` - Ledger instance UUID
    - `:trace_context` - Consumer-supplied tracing context (map or nil)
  """
  @spec transaction_archived(map()) :: :ok
  def transaction_archived(metadata) do
    execute([:double_entry_ledger, :transaction, :archived], metadata)
  end

  @doc """
  Emits an account created event.

  ## Metadata

    - `:account_address` - Account address
    - `:instance_id` - Ledger instance UUID
    - `:type` - Account type (`:asset`, `:liability`, etc.)
    - `:currency` - Account currency atom
    - `:trace_context` - Consumer-supplied tracing context (map or nil)
  """
  @spec account_created(map()) :: :ok
  def account_created(metadata) do
    execute([:double_entry_ledger, :account, :created], metadata)
  end

  @doc """
  Emits an account updated event.

  ## Metadata

    - `:account_address` - Account address
    - `:instance_id` - Ledger instance UUID
    - `:trace_context` - Consumer-supplied tracing context (map or nil)
  """
  @spec account_updated(map()) :: :ok
  def account_updated(metadata) do
    execute([:double_entry_ledger, :account, :updated], metadata)
  end

  @doc """
  Emits an instance created event.

  ## Metadata

    - `:instance_id` - Instance UUID
  """
  @spec instance_created(map()) :: :ok
  def instance_created(metadata) do
    execute([:double_entry_ledger, :instance, :created], metadata)
  end

  @doc """
  Emits an instance processor start event.

  ## Metadata

    - `:instance_id` - Instance UUID being processed
    - `:owner_id` - the processor's lease owner id (`prefix:node:uuid`), the
      same value stamped as `processor_id` on the rows it claims
  """
  @spec instance_processor_start(map()) :: :ok
  def instance_processor_start(metadata) do
    execute([:double_entry_ledger, :instance_processor, :start], metadata)
  end

  @doc """
  Emits an instance processor stop event.

  ## Metadata

    - `:instance_id` - Instance UUID that was being processed
  """
  @spec instance_processor_stop(map()) :: :ok
  def instance_processor_stop(metadata) do
    execute([:double_entry_ledger, :instance_processor, :stop], metadata)
  end

  @doc """
  Emits a cleanup-stalled event: an `InstanceProcessor` gave up the ledger
  because the lease row stayed locked across every retry of the cleanup write
  it owed a queue row. Alert on this; it means something that is not a
  successor is holding the lease row.

  The rows the processor left `:processing` are rescheduled by the next owner's
  acquisition, but not necessarily at once: the same lock holder blocks that
  acquisition too, so until it lets go the successor backs off and retries.
  The processor then releases its lease with `reason: :cleanup_stalled`, when
  the row lets it.

  ## Metadata
    - `:instance_id`, `:owner_id`, `:fencing_token`, `:coordination`
    - `:attempts` - consecutive `:busy` outcomes before giving up
    - `:cleanup` - `:revert` or `:crash_retry`
  """
  @spec cleanup_stalled(map()) :: :ok
  def cleanup_stalled(metadata) do
    execute([:double_entry_ledger, :instance_processor, :cleanup_stalled], metadata)
  end

  @doc """
  Emits a lease acquired event, after the acquisition committed.

  ## Metadata
    - `:instance_id`, `:owner_id`, `:fencing_token`
    - `:takeover` - `true` when the previous owner expired without releasing
    - `:previous_owner_id` - previous owner, or nil for a fresh lease
    - `:orphans` - number of `:processing` rows rescheduled by the acquisition
    - `:coordination` - who nominated this owner: the `Coordinator` strategy
      (`:database_polling`) or `:manual`. Present on all four lease events.
  """
  @spec lease_acquired(map()) :: :ok
  def lease_acquired(metadata), do: execute([:double_entry_ledger, :lease, :acquired], metadata)

  @doc "Emits a lease renewed event from an idle heartbeat. Metadata: `:instance_id`, `:owner_id`, `:fencing_token`, `:coordination`."
  @spec lease_renewed(map()) :: :ok
  def lease_renewed(metadata), do: execute([:double_entry_ledger, :lease, :renewed], metadata)

  @doc """
  Emits a lease lost event: an owner-filtered update matched zero rows
  because another owner holds the ledger. Alert on this.

  ## Metadata
    - `:instance_id`, `:owner_id`, `:fencing_token`, `:coordination`
    - `:source` - `:renewal`, `:claim`, or `:transaction`
  """
  @spec lease_lost(map()) :: :ok
  def lease_lost(metadata), do: execute([:double_entry_ledger, :lease, :lost], metadata)

  @doc """
  Emits a lease released event, after the release committed.

  ## Metadata
    - `:instance_id`, `:owner_id`, `:fencing_token`, `:coordination`
    - `:reason` - `:drained`, `:shutdown`, `:cleanup_stalled` (the processor
      gave the ledger up after a cleanup stayed busy; see `cleanup_stalled/1`),
      `:manual`, `:start_failed`, or `:monitor_down` (the acquisition task saw
      its monitor die before replying)
  """
  @spec lease_released(map()) :: :ok
  def lease_released(metadata), do: execute([:double_entry_ledger, :lease, :released], metadata)

  @doc """
  Emits the appropriate transaction lifecycle event based on the transaction's state.

  Dispatches to `transaction_created/1`, `transaction_posted/1`, or
  `transaction_archived/1` based on the transaction's status and whether it
  has been modified since creation (via `inserted_at == updated_at`).

  ## Parameters

    - `transaction` - The `Transaction` struct
    - `trace_context` - Consumer-supplied tracing context (map or nil)
  """
  @spec emit_transaction(Ecto.Schema.t(), map() | nil) :: :ok
  def emit_transaction(transaction, trace_context) do
    meta = %{
      transaction_id: transaction.id,
      instance_id: transaction.instance_id,
      trace_context: trace_context
    }

    case transaction.status do
      :pending ->
        transaction_created(Map.put(meta, :status, :pending))

      :posted ->
        if transaction.inserted_at == transaction.updated_at do
          transaction_created(Map.put(meta, :status, :posted))
        else
          transaction_posted(meta)
        end

      :archived ->
        transaction_archived(meta)

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end

  @doc """
  Emits the appropriate account lifecycle event based on whether the account
  was just created or updated.

  Dispatches to `account_created/1` or `account_updated/1` based on whether
  the account has been modified since creation (via `inserted_at == updated_at`).

  ## Parameters

    - `account` - The `Account` struct
    - `trace_context` - Consumer-supplied tracing context (map or nil)
  """
  @spec emit_account(Ecto.Schema.t(), map() | nil) :: :ok
  def emit_account(account, trace_context) do
    meta = %{
      account_address: account.address,
      instance_id: account.instance_id,
      trace_context: trace_context
    }

    if account.inserted_at == account.updated_at do
      account_created(Map.merge(meta, %{type: account.type, currency: account.currency}))
    else
      account_updated(meta)
    end
  rescue
    _ -> :ok
  end

  defp execute(event, metadata) do
    :telemetry.execute(event, %{system_time: System.system_time()}, metadata)
  rescue
    _ -> :ok
  end

  # Phoenix LiveDashboard integration — only defined when telemetry_metrics is available
  if Code.ensure_loaded?(Telemetry.Metrics) do
    @doc """
    Returns a list of recommended `Telemetry.Metrics` definitions for Phoenix LiveDashboard.

    Add these to your application's telemetry module:

        def metrics do
          MyApp.my_metrics() ++ DoubleEntryLedger.Telemetry.dashboard_metrics()
        end

    Then reference it in your LiveDashboard route:

        live_dashboard "/dashboard", metrics: MyAppWeb.Telemetry

    Requires the optional `telemetry_metrics` dependency.
    """
    @spec dashboard_metrics() :: [Telemetry.Metrics.t()]
    def dashboard_metrics do
      import Telemetry.Metrics

      [
        summary("double_entry_ledger.command.process.stop.duration",
          unit: {:native, :millisecond},
          tags: [:action, :source]
        ),
        counter("double_entry_ledger.command.enqueue.system_time",
          tags: [:action, :source]
        ),
        counter("double_entry_ledger.command.claim.system_time"),
        counter("double_entry_ledger.command.retry.system_time",
          tags: [:status]
        ),
        counter("double_entry_ledger.command.dead_letter.system_time"),
        counter("double_entry_ledger.command.recovered.system_time"),
        counter("double_entry_ledger.command.idempotency_hit.system_time",
          tags: [:action, :source]
        ),
        counter("double_entry_ledger.occ.retry.system_time",
          tags: [:module]
        ),
        counter("double_entry_ledger.transaction.created.system_time",
          tags: [:status]
        ),
        counter("double_entry_ledger.transaction.posted.system_time"),
        counter("double_entry_ledger.transaction.archived.system_time"),
        counter("double_entry_ledger.account.created.system_time",
          tags: [:type, :currency]
        ),
        counter("double_entry_ledger.account.updated.system_time"),
        counter("double_entry_ledger.instance.created.system_time"),
        counter("double_entry_ledger.lease.acquired.system_time", tags: [:takeover]),
        counter("double_entry_ledger.lease.renewed.system_time"),
        counter("double_entry_ledger.lease.lost.system_time", tags: [:source]),
        counter("double_entry_ledger.lease.released.system_time", tags: [:reason])
      ]
    end
  end
end
