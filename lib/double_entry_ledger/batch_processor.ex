defmodule DoubleEntryLedger.BatchProcessor do
  @moduledoc """
  Pure fold + orchestrator for batched `:create_transaction` and
  `:update_transaction` commands.

  `simulate_batch/2` is the in-memory simulation that decides which
  commands in a batch will succeed, which will fail, and what the
  merged post-batch account state looks like — no DB calls, no IO,
  no system-time reads. The orchestrator `run_batch/2` wraps it with
  the extraction, batched lookups, enrichment, write, and retry
  logic.

  ## Input shape (`t:command_input/0`)

  Build via `extract_one/1` (private). Creates produce the full shape
  at extraction time; updates are built in two stages because they
  need data from the existing pending transaction:

  Stage 1 — `extract_one/1` for `:update_transaction` produces a
  PARTIAL input with `:action`, `:command`, `:status`, `:entries`
  (NEW values from the transformer; or `[]` when the schema layer
  stripped them for `:archived`).

  Stage 2 — `enrich_updates_with_existing/2` (inside the retry loop)
  fills in `:transaction_id` (existing tx's id), `:transition`,
  `:journal_event_id`, and per-entry `:id` + `:old_value`. The fold
  and writer only ever see Stage 2.

  Creates skip Stage 2 — their `:transaction_id` / `:journal_event_id`
  are generated upfront in `extract_one/1`, and the entries already
  carry `:account_id`/`:type`/`:value` from the transformer.

  ## Output

  See `t:write_plan/0`. `successes` are returned in claim order;
  `failures` likewise. `merged_accounts` only contains accounts that
  changed during the batch (untouched accounts are omitted so the
  writer can skip the `UPDATE`).

  Same-batch dependency detection (`same_batch_dependency/1`) runs
  before enrichment to catch create→create, create→update or
  update→update collisions on the same `(instance_id, source,
  source_idempk)` triple and divert them to failures with the
  appropriate reason.

  ## Idempotency keys

  The batch reads the existing keys of its creates and updates in one SELECT
  per attempt and takes the keys of what it applies in the same database
  transaction as the rest of the write.

  A command refused because its key already exists is dead-lettered with
  `:idempotency_violation`, as on the single-command path: keys are never
  deleted, so a retry would be refused again. A command that repeats the key
  of an earlier command in the same batch cannot be refused yet, since the
  earlier command's key is not committed and it may still fail: it waits as
  `{:duplicate_in_batch, first_command_id}` (queue status `:pending`) and is
  refused or applied on its retry, after this batch commits.

  Creates follow the single-command path, which takes a create's key with
  the transaction (see `DoubleEntryLedger.Occ.Occable.build_multi/1`): a
  create whose key already exists is refused, and every create after the
  first with the same `(instance_id, source, source_idempk)` in one batch
  waits, since they share one key. An applied create takes its key; a create
  that fails takes none.

  A payload the transformer cannot map never becomes mappable on retry, so,
  as on the single-command path, an unmappable create or update is
  dead-lettered at once with reason `{:transformer_error, _}` and takes its
  key with the dead letter: a re-send is refused, and a corrected command is
  sent with a fresh key. An unmappable command whose key exists is refused;
  one that follows an earlier command with its key in the batch waits, and
  so does a mapped command that follows an unmappable one with its key. A
  create with no entries
  (`{:transformer_error, :no_entries_provided}`) is a validation failure on
  the single-command path, so it is dead-lettered and takes no key.

  Updates follow the single-command path's key rule (see
  `UpdateTransactionCommand.build_transaction/4`): an update whose create
  is settled (processed, not found, or dead-lettered) is refused with
  `:idempotency_violation` when its key already exists, and otherwise takes
  its key in the batch's write — when it is applied, and when it is
  dead-lettered for a missing or dead-lettered create. An update whose create
  is not processed yet takes no key and is not refused by one: it waits and
  must be able to retry.

  ## Updates of a posted or archived transaction

  An update finds its transaction through `pending_transaction_lookup`,
  which holds pending transactions only: the row is deleted when the
  transaction is posted or archived, and a transaction created as posted
  never has one. For updates without a row (and without an existing key) the
  batch reads the creates' journal events in one more SELECT; when that
  finds a posted or archived transaction the update fails with
  `:transaction_not_pending`, otherwise with `:create_command_not_found`. A
  batch whose updates all have a lookup row does not run that SELECT. A
  posted or archived transaction is final, so `:transaction_not_pending` is
  dead-lettered at once and, like every update the transaction rejects on
  the single-command path, takes no key.
  """

  require Logger

  import Ecto.Query, only: [from: 2, dynamic: 2]

  alias DoubleEntryLedger.{
    Account,
    Balance,
    Command,
    Entry,
    JournalEvent,
    PendingTransactionLookup,
    Telemetry,
    Transaction
  }

  alias DoubleEntryLedger.Command.IdempotencyKey
  alias DoubleEntryLedger.CommandQueue.{Lease, Scheduling}
  alias DoubleEntryLedger.Stores.{BatchTransactionStoreHelper, TransactionStoreHelper}
  alias DoubleEntryLedger.Workers.CommandWorker.TransactionCommandTransformer

  @schema_prefix DoubleEntryLedger.Config.schema_prefix()

  @typedoc """
  Pre-extracted command input. `transaction_id` is generated by the
  orchestrator upfront so we don't depend on DB-generated IDs.

  For `:create_transaction`, all fields are populated by `extract_one/1`
  before the fold runs.

  For `:update_transaction`, the input is built in two stages:
    * Stage 1 — `extract_one/1` produces `:action`, `:command`, `:status`,
      `:entries` (NEW values from the transformer). No `:transaction_id`,
      `:transition`, or `:journal_event_id` yet.
    * Stage 2 — `enrich_updates_with_existing/2` (see B4) adds
      `:transaction_id` (existing tx), `:journal_event_id` (new),
      `:transition`, and per-entry `:id` + `:old_value`. The fold
      (`simulate_batch/2`) only ever sees Stage 2.
  """
  @type command_input :: %{
          required(:command) => Command.t(),
          required(:action) => :create_transaction | :update_transaction,
          required(:status) => :posted | :pending | :archived,
          required(:entries) => [entry()],
          optional(:transaction_id) => Ecto.UUID.t(),
          optional(:journal_event_id) => Ecto.UUID.t(),
          optional(:transition) => :pending_to_posted | :pending_to_pending | :pending_to_archived
        }

  @typedoc """
  Plain-map entry as produced by the transformer (Money value).

  For `:update_transaction` Stage 2, entries also carry `:id` (existing
  entry id, re-used) and `:old_value` (the original value being
  reversed). Both are filled in by `enrich_updates_with_existing/2`.
  """
  @type entry :: %{
          required(:account_id) => Ecto.UUID.t(),
          required(:type) => :debit | :credit,
          required(:value) => Money.t() | %{amount: integer(), currency: atom()},
          optional(:id) => Ecto.UUID.t(),
          optional(:old_value) => Money.t() | %{amount: integer(), currency: atom()}
        }

  @typedoc """
  An entry plus the post-this-entry account snapshot, used by callers
  to write balance_history_entries. `account_after` reflects the state
  immediately after **this** entry was applied — not the post-batch
  state. This is essential for BalanceHistoryEntry per-entry granularity.
  """
  @type entry_with_snapshot :: %{
          required(:account_id) => Ecto.UUID.t(),
          required(:type) => :debit | :credit,
          required(:value) => Money.t() | %{amount: integer(), currency: atom()},
          required(:account_after) => Account.t(),
          optional(:id) => Ecto.UUID.t(),
          optional(:old_value) => Money.t() | %{amount: integer(), currency: atom()}
        }

  @type success_record :: %{
          required(:command) => Command.t(),
          required(:action) => :create_transaction | :update_transaction,
          required(:transaction_id) => Ecto.UUID.t(),
          required(:status) => :posted | :pending | :archived,
          required(:entries) => [entry_with_snapshot()],
          optional(:transition) => :pending_to_posted | :pending_to_pending | :pending_to_archived
        }

  @typedoc """
  Reason a command fails in the fold. Field/message pairs preserve the
  surface from `Account.compute_balance_changes/3` and friends.
  """
  @type fold_failure_reason ::
          {:unbalanced}
          | {:account_not_found, Ecto.UUID.t()}
          | {:balance_change_error, atom(), String.t()}

  @typedoc """
  Reason payload for a failed command: a fold failure, or a refusal or wait
  decided before the fold.

    * Extraction: `{:unsupported_action, action}`, `{:transformer_error, reason}`.
    * Same-batch dependencies, which wait for the named command:
      `{:create_pending_in_batch, id}`, `{:duplicate_update_in_batch, id}`,
      `{:duplicate_in_batch, id}`.
    * Idempotency key: `:idempotency_violation`.
    * Update enrichment: `:create_command_not_processed` (waits),
      `:create_command_not_found`, `:create_command_in_dead_letter`,
      `:transaction_not_pending` (the transaction is posted or archived),
      `:entry_count_mismatch`, `:entry_account_mismatch`,
      `:entry_type_changed`.

  `DoubleEntryLedger.Stores.BatchTransactionStoreHelper` maps each reason to
  the command's queue status.
  """
  @type failure_reason ::
          fold_failure_reason()
          | {:unsupported_action, atom()}
          | {:transformer_error, atom()}
          | {:create_pending_in_batch, Ecto.UUID.t()}
          | {:duplicate_update_in_batch, Ecto.UUID.t()}
          | {:duplicate_in_batch, Ecto.UUID.t()}
          | :idempotency_violation
          | :create_command_not_processed
          | :create_command_not_found
          | :create_command_in_dead_letter
          | :transaction_not_pending
          | :entry_count_mismatch
          | :entry_account_mismatch
          | :entry_type_changed

  @type failure_record :: %{
          required(:command) => Command.t(),
          required(:reason) => failure_reason(),
          optional(:next_retry_after) => DateTime.t() | nil
        }

  @type merged_account_state :: %{
          posted: Balance.t(),
          pending: Balance.t(),
          available: integer(),
          old_lock_version: integer(),
          new_lock_version: integer()
        }

  @type write_plan :: %{
          successes: [success_record()],
          failures: [failure_record()],
          merged_accounts: %{Ecto.UUID.t() => merged_account_state()}
        }

  @doc """
  Simulates a batch of `:create_transaction` commands against an
  in-memory map of accounts.

  Iterates the inputs in order. Each command applies all its entries
  atomically: every entry must validate against the running account
  state for the command to succeed. If any entry fails, the command's
  partial changes are dropped and the next command sees the **un**advanced
  state — matching legacy serial semantics.

  ## Parameters

    * `command_inputs` — list of `t:command_input/0` in claim order
    * `initial_accounts` — `%{account_id => Account.t()}` covering every
      account referenced by any entry in any command. Caller is
      responsible for the preload SELECT.

  ## Returns

  A `t:write_plan/0`. `successes` and `failures` are in claim order;
  `merged_accounts` only contains accounts whose `lock_version`
  advanced (i.e. were touched by at least one successful entry).

  Pure: no DB, no IO, no system-time reads.
  """
  @spec simulate_batch([command_input()], %{Ecto.UUID.t() => Account.t()}) :: write_plan()
  def simulate_batch(command_inputs, initial_accounts) when is_list(command_inputs) do
    initial_lock_versions = Map.new(initial_accounts, fn {id, acc} -> {id, acc.lock_version} end)

    initial_state = %{
      accounts: initial_accounts,
      successes: [],
      failures: []
    }

    final_state = Enum.reduce(command_inputs, initial_state, &fold_one_command/2)

    %{
      successes: Enum.reverse(final_state.successes),
      failures: Enum.reverse(final_state.failures),
      merged_accounts: build_merged_accounts(final_state.accounts, initial_lock_versions)
    }
  end

  # ── internals ─────────────────────────────────────────────────────

  @spec fold_one_command(command_input(), map()) :: map()
  defp fold_one_command(input, state) do
    case try_apply_command(state.accounts, input) do
      {:ok, advanced_accounts, success_record} ->
        %{state | accounts: advanced_accounts, successes: [success_record | state.successes]}

      {:error, reason} ->
        failure = %{command: input.command, reason: reason}
        # accounts unchanged: failed commands do not advance running state
        %{state | failures: [failure | state.failures]}
    end
  end

  @spec try_apply_command(map(), command_input()) ::
          {:ok, map(), success_record()} | {:error, fold_failure_reason()}
  defp try_apply_command(
         accounts,
         %{action: :update_transaction, transition: transition, entries: entries} = input
       ) do
    with :ok <- assert_balanced(entries),
         {:ok, advanced_accounts, snapshots} <- apply_entries(accounts, entries, transition) do
      {:ok, advanced_accounts,
       %{
         command: input.command,
         action: :update_transaction,
         transaction_id: input.transaction_id,
         status: input.status,
         transition: transition,
         entries: Enum.reverse(snapshots)
       }}
    end
  end

  defp try_apply_command(accounts, %{status: status, entries: entries} = input)
       when status in [:posted, :pending] do
    with :ok <- assert_balanced(entries),
         {:ok, advanced_accounts, snapshots} <- apply_entries(accounts, entries, status) do
      {:ok, advanced_accounts,
       %{
         command: input.command,
         action: :create_transaction,
         transaction_id: input.transaction_id,
         status: status,
         entries: Enum.reverse(snapshots)
       }}
    end
  end

  @spec assert_balanced([entry()]) :: :ok | {:error, fold_failure_reason()}
  defp assert_balanced(entries) do
    case Transaction.assert_balanced(entries) do
      :ok -> :ok
      {:error, :unbalanced} -> {:error, {:unbalanced}}
    end
  end

  @spec apply_entries(map(), [entry()], DoubleEntryLedger.Types.trx_types()) ::
          {:ok, map(), [entry_with_snapshot()]} | {:error, fold_failure_reason()}
  defp apply_entries(accounts, entries, trx) do
    # Reduce_while over entries. Each successful entry advances a *local*
    # accounts copy; if any entry fails, the entire command rolls back —
    # so we discard the local copy and return the original `accounts` to
    # the caller via the error branch (state unchanged for this command).
    Enum.reduce_while(entries, {:ok, accounts, []}, fn entry, {:ok, accs, snaps} ->
      case apply_entry(accs, entry, trx) do
        {:ok, next_account} ->
          snapshot = Map.put(entry, :account_after, next_account)
          {:cont, {:ok, Map.put(accs, next_account.id, next_account), [snapshot | snaps]}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  @spec apply_entry(map(), entry(), DoubleEntryLedger.Types.trx_types()) ::
          {:ok, Account.t()} | {:error, fold_failure_reason()}
  defp apply_entry(accounts, entry, trx) do
    case Map.fetch(accounts, entry.account_id) do
      {:ok, account} -> apply_balance_change(account, entry, trx)
      :error -> {:error, {:account_not_found, entry.account_id}}
    end
  end

  defp apply_balance_change(account, entry, trx) do
    case Account.compute_balance_changes(account, entry, trx) do
      {:ok, change} -> {:ok, Account.apply_balance_change(account, change)}
      {:error, field, message} -> {:error, {:balance_change_error, field, message}}
    end
  end

  @spec build_merged_accounts(map(), map()) :: %{Ecto.UUID.t() => merged_account_state()}
  defp build_merged_accounts(final_accounts, initial_lock_versions) do
    Enum.reduce(final_accounts, %{}, fn {id, final}, acc ->
      old = Map.fetch!(initial_lock_versions, id)

      if old == final.lock_version do
        acc
      else
        Map.put(acc, id, %{
          posted: final.posted,
          pending: final.pending,
          available: final.available,
          old_lock_version: old,
          new_lock_version: final.lock_version
        })
      end
    end)
  end

  # ────────────────────────────────────────────────────────────────────
  # ── run_batch/2: Step 5 orchestrator ────────────────────────────────
  # ────────────────────────────────────────────────────────────────────

  @typedoc "Per-command success record returned by `run_batch/2`."
  @type success_summary :: %{command_id: Ecto.UUID.t(), transaction_id: Ecto.UUID.t()}

  @typedoc "Per-command failure record returned by `run_batch/2`."
  @type failure_summary :: %{command_id: Ecto.UUID.t(), reason: term()}

  @typedoc "Public return shape of `run_batch/2`."
  @type run_batch_result :: %{
          successes: [success_summary()],
          failures: [failure_summary()]
        }

  @doc """
  Orchestrates a batch of `:create_transaction` and
  `:update_transaction` commands end-to-end: filters/extracts entries,
  runs same-batch dep detection, preloads accounts, enriches update
  inputs from the existing transactions, simulates the fold, writes
  the success CTE + failure UPDATE inside one `Repo.transaction/1`,
  and retries-with-split on `Ecto.StaleEntryError`.

  ## Behaviour summary

    * Empty input → `{:ok, %{successes: [], failures: []}}` immediately,
      no DB activity.
    * Commands whose `command_map.action` is neither `:create_transaction`
      nor `:update_transaction` become failures with reason
      `{:unsupported_action, action}` and are dead-lettered at once.
    * Commands whose entries can't be extracted via
      `TransactionCommandTransformer.transaction_data_to_transaction_map/2`
      become failures with reason `{:transformer_error, reason}` and are
      dead-lettered at once; an unmappable command takes its key unless it is
      refused as a replay. A create with no entries
      (`{:transformer_error, :no_entries_provided}`) is dead-lettered too but
      takes no key, as on the single-command path.
    * A `:create_transaction` whose idempotency key already exists becomes a
      failure with reason `:idempotency_violation` and is dead-lettered, as
      on the single-command path. One that repeats the `source` and
      `source_idempk` of an earlier create in the same batch waits with
      `{:duplicate_in_batch, first_command_id}` (queue status `:pending`).
    * An `:update_transaction` whose create is settled and whose idempotency
      key already exists becomes a failure with reason
      `:idempotency_violation` and is dead-lettered, as on the
      single-command path.
    * Applied creates and updates, and updates dead-lettered for a missing
      or dead-lettered create, take their key in the same database
      transaction as the rest of the write.
    * Successful subset is folded with `simulate_batch/2`, then both
      writers run inside `Repo.transaction/1`.
    * On `Ecto.StaleEntryError`: re-preloads accounts, re-runs fold,
      retries up to `:max_batch_retries` times (default 3, configurable
      via `:double_entry_ledger, :max_batch_retries`).
    * On lease loss: returns `{:error, :lease_lost}` — another node owns the
      ledger and nothing was written. On lease contention:
      `{:error, :lease_busy}` — the lease row lock was not granted within
      `CommandQueue.Config.lease_lock_timeout_ms/0`, again with nothing
      written. Both are immediate: no retry, no split.
    * On retry exhaustion AND `length(commands) > 1`: splits the batch
      in half and recurses on each half. Combines results.
    * On retry exhaustion with `length(commands) <= 1`: propagates
      `{:error, %Ecto.StaleEntryError{}}`.
    * On any other DB error: propagates `{:error, reason}` — the caller
      decides whether to fall back to per-cmd processing.
    * Raises `ArgumentError` before reading or writing anything when the
      commands do not all carry the identical `lease_grant`, or when a
      command's grant is for a ledger other than its own `instance_id`. A
      batch whose commands all carry `nil` runs unfenced, as before.

  ## Return shape

      {:ok, %{
        successes: [%{command_id: uuid, transaction_id: uuid}, ...],
        failures:  [%{command_id: uuid, reason: term},          ...]
      }}

  Order is not guaranteed to match input claim order; callers can
  re-sort by `command_id` if they need deterministic ordering.
  """
  @spec run_batch([Command.t()], Ecto.Repo.t()) ::
          {:ok, run_batch_result()} | {:error, term()}
  def run_batch(commands, repo \\ DoubleEntryLedger.Config.repo())

  def run_batch([], _repo), do: {:ok, %{successes: [], failures: []}}

  def run_batch(commands, repo) when is_list(commands) do
    # One `now` for all rows in this logical batch (retries reuse it;
    # split recursion calls generate their own).
    now = DateTime.utc_now()
    started = System.monotonic_time()

    # Resolved before anything else so a batch with mismatched grants raises
    # before any read or write.
    grant = batch_grant(commands)

    {command_inputs, initial_failures} = extract_inputs(commands)

    case write_with_retry(command_inputs, initial_failures, commands, grant, repo, now, 0) do
      {:ok, write_plan} ->
        emit_per_command_telemetry(
          write_plan,
          System.monotonic_time() - started,
          length(commands)
        )

        {:ok, summarize(write_plan)}

      {:error, %Ecto.StaleEntryError{} = stale} ->
        # Retries exhausted on this batch. If we can split, split.
        # Otherwise (length 1 or 0) propagate.
        handle_split_or_give_up(commands, stale, repo)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Reproduce the legacy per-command telemetry surface for the whole batch so
  # dashboards see the same events under either path (plan: "same events as
  # today, with :batch_size added as a tag"):
  #
  #   * a `[:command, :process, :start]` + `:stop` span per processed command
  #     (successes AND failures — validation failures don't raise, so like
  #     the single-cmd path they get :stop, not :exception), carrying the
  #     legacy span metadata plus :batch_size. Duration is the batch wall
  #     time split evenly across processed commands — an approximation, since
  #     the batch is a single DB transaction.
  #   * the matching transaction lifecycle event per success, mirroring
  #     `Telemetry.emit_transaction/2`.
  defp emit_per_command_telemetry(write_plan, batch_duration, batch_size) do
    processed = write_plan.successes ++ write_plan.failures
    emit_command_spans(processed, batch_duration, batch_size)
    Enum.each(write_plan.successes, &emit_transaction_lifecycle/1)
  end

  defp emit_command_spans([], _batch_duration, _batch_size), do: :ok

  defp emit_command_spans(processed, batch_duration, batch_size) do
    per_cmd_duration = div(batch_duration, length(processed))
    Enum.each(processed, &emit_command_span(&1.command, per_cmd_duration, batch_size))
  end

  # A command refused for its idempotency key was dead-lettered in the batch
  # that just committed; it is reported as the single-command path reports it.
  defp emit_idempotency_hits(failures) do
    for %{reason: :idempotency_violation, command: command} <- failures do
      Telemetry.command_idempotency_hit(
        command.command_map,
        command.instance_id,
        command.trace_context
      )
    end

    :ok
  end

  # Synthesize the :start/:stop pair `Telemetry.command_process_span/2` emits
  # via `:telemetry.span`, sharing one span context so consumers can pair
  # them, and tagging the batch size.
  defp emit_command_span(command, duration, batch_size) do
    metadata =
      command
      |> span_metadata()
      |> Map.merge(%{batch_size: batch_size, telemetry_span_context: make_ref()})

    stop_monotonic = System.monotonic_time()

    :telemetry.execute(
      [:double_entry_ledger, :command, :process, :start],
      %{monotonic_time: stop_monotonic - duration, system_time: System.system_time()},
      metadata
    )

    :telemetry.execute(
      [:double_entry_ledger, :command, :process, :stop],
      %{duration: duration, monotonic_time: stop_monotonic},
      metadata
    )
  end

  # Same shape as CommandWorker's private span_metadata/1.
  defp span_metadata(%Command{command_map: command_map} = command) do
    %{
      action: Map.get(command_map, :action) || Map.get(command_map, "action"),
      instance_id: command.instance_id,
      source: Map.get(command_map, :source) || Map.get(command_map, "source"),
      trace_context: command.trace_context
    }
  end

  # Mirror `Telemetry.emit_transaction/2`'s status → event mapping. Failures
  # never reach here (no transaction). The catch-all keeps a future
  # status/transition from ever crashing post-commit telemetry.
  defp emit_transaction_lifecycle(%{action: :create_transaction} = success) do
    Telemetry.transaction_created(Map.put(transaction_meta(success), :status, success.status))
  end

  defp emit_transaction_lifecycle(%{transition: :pending_to_posted} = success) do
    Telemetry.transaction_posted(transaction_meta(success))
  end

  defp emit_transaction_lifecycle(%{transition: :pending_to_archived} = success) do
    Telemetry.transaction_archived(transaction_meta(success))
  end

  defp emit_transaction_lifecycle(%{transition: :pending_to_pending} = success) do
    # A still-pending transaction emits :created(:pending) in legacy
    # `emit_transaction/2` regardless of create-vs-update; mirror that.
    Telemetry.transaction_created(Map.put(transaction_meta(success), :status, :pending))
  end

  defp emit_transaction_lifecycle(_success), do: :ok

  defp transaction_meta(success) do
    %{
      transaction_id: success.transaction_id,
      instance_id: success.command.instance_id,
      trace_context: success.command.trace_context
    }
  end

  # ── extract: filter unsupported actions + run transformer ────────

  # Returns {command_inputs_for_fold, initial_failure_records}.
  # Accepts a list of `Command.t()` and produces fold-ready inputs.
  @spec extract_inputs([Command.t()]) :: {[command_input()], [failure_record()]}
  defp extract_inputs(commands) do
    {inputs_rev, failures_rev} =
      Enum.reduce(commands, {[], []}, fn cmd, {inputs, failures} ->
        case extract_one(cmd) do
          {:ok, input} -> {[input | inputs], failures}
          {:error, failure} -> {inputs, [failure | failures]}
        end
      end)

    {Enum.reverse(inputs_rev), Enum.reverse(failures_rev)}
  end

  @spec extract_one(Command.t()) :: {:ok, command_input()} | {:error, failure_record()}
  defp extract_one(%Command{command_map: %{action: :create_transaction, payload: payload}} = cmd) do
    case TransactionCommandTransformer.transaction_data_to_transaction_map(
           payload,
           cmd.instance_id
         ) do
      {:ok, %{entries: entries, status: status}} when is_list(entries) ->
        # Stamp entry ids and a journal_event_id upfront so the fold's
        # `entry_with_snapshot` records carry their final ids and the
        # writer's CTEs can reference them without RETURNING coordination.
        stamped_entries =
          Enum.map(entries, fn entry ->
            Map.put_new_lazy(entry, :id, &Ecto.UUID.generate/0)
          end)

        {:ok,
         %{
           command: cmd,
           action: :create_transaction,
           transaction_id: Ecto.UUID.generate(),
           journal_event_id: Ecto.UUID.generate(),
           status: status,
           entries: stamped_entries
         }}

      {:ok, _no_entries} ->
        # The transformer accepts empty/nil entries — but a batched
        # create with no entries is nonsensical. Reject.
        {:error, %{command: cmd, reason: {:transformer_error, :no_entries_provided}}}

      {:error, reason} ->
        {:error, %{command: cmd, reason: {:transformer_error, reason}}}
    end
  end

  defp extract_one(%Command{command_map: %{action: :update_transaction, payload: payload}} = cmd) do
    case TransactionCommandTransformer.transaction_data_to_transaction_map(
           payload,
           cmd.instance_id
         ) do
      {:ok, %{entries: entries, status: status}} when is_list(entries) ->
        # Stage 1 partial input. `enrich_updates_with_existing/2` (B4)
        # fills in `:transaction_id`, `:journal_event_id`, `:transition`,
        # and per-entry `:id` + `:old_value` before the fold sees this.
        {:ok,
         %{
           command: cmd,
           action: :update_transaction,
           status: status,
           entries: entries
         }}

      {:ok, %{status: status}} ->
        # No entries in the payload — valid for updates because
        # `TransactionData.update_command_changeset/2` strips entries
        # for `:archived` (and for `:posted` with no entries).
        # Enrichment will populate `:entries` from the existing
        # transaction.
        {:ok,
         %{
           command: cmd,
           action: :update_transaction,
           status: status,
           entries: []
         }}

      {:error, reason} ->
        {:error, %{command: cmd, reason: {:transformer_error, reason}}}
    end
  end

  defp extract_one(%Command{command_map: %{action: action}} = cmd) do
    {:error, %{command: cmd, reason: {:unsupported_action, action}}}
  end

  # ── preload: one SELECT for every account referenced ─────────────

  @spec preload_accounts([command_input()], Ecto.Repo.t()) ::
          %{Ecto.UUID.t() => Account.t()}
  defp preload_accounts([], _repo), do: %{}

  defp preload_accounts(command_inputs, repo) do
    ids =
      command_inputs
      |> Enum.flat_map(fn %{entries: entries} -> Enum.map(entries, & &1.account_id) end)
      |> Enum.uniq()

    case ids do
      [] ->
        %{}

      _ ->
        repo.all(from(a in Account, prefix: ^@schema_prefix, where: a.id in ^ids))
        |> Map.new(&{&1.id, &1})
    end
  end

  # ── simulate + write with retry on stale ─────────────────────────

  # Returns `{:ok, write_plan}` on success (containing all successes
  # AND all failures, to be summarized by `run_batch/2`), or
  # `{:error, %Ecto.StaleEntryError{}}` on retry exhaustion, or
  # `{:error, reason}` on any other DB error.
  @spec write_with_retry(
          [command_input()],
          [failure_record()],
          [Command.t()],
          Lease.Grant.t() | nil,
          Ecto.Repo.t(),
          DateTime.t(),
          non_neg_integer()
        ) :: {:ok, write_plan()} | {:error, term()}
  defp write_with_retry(command_inputs, initial_failures, commands, grant, repo, now, attempt) do
    # B4 same-batch dep detection runs FIRST: same triple appearing on a
    # create+update (the update can't see the still-uncommitted create)
    # or on multiple updates (double-reversal) both produce diverted
    # failures with a more informative reason than the :create_command_*
    # check would yield; a repeated create replays the first one's key.
    # Idempotent across retries.
    {survivors, dep_failures} = same_batch_dependency(command_inputs)

    {unmappable, other_initial_failures} = Enum.split_with(initial_failures, &unmappable?/1)

    # One SELECT for the idempotency keys of every surviving create and
    # update and every unmappable command, re-read per attempt so a key
    # taken concurrently since the last attempt is seen. A create whose key
    # exists is refused here.
    existing_keys = load_existing_keys(survivors ++ unmappable, repo)
    {survivors, replay_failures} = refuse_replayed_creates(survivors, existing_keys)

    {survivors, unmappable_failures} =
      settle_unmappable(survivors, unmappable, existing_keys, commands)

    # B4 enrichment: load existing transactions for every surviving
    # :update_transaction input, run per-update validations, fill in
    # :transaction_id / :transition / :journal_event_id / per-entry
    # :id+:old_value. Updates that fail validation are diverted to
    # enrich_failures. Re-runs per retry attempt; results are NOT
    # carried across retries.
    {final_inputs, enrich_failures} =
      enrich_updates_with_existing(survivors, existing_keys, repo)

    # Preload accounts AFTER enrichment so that update inputs with
    # entries inferred from the existing transaction (e.g., :archived
    # whose payload entries were stripped by the schema layer) have
    # their account_ids populated and visible to preload_accounts/2.
    accounts = preload_accounts(final_inputs, repo)

    fold_plan = simulate_batch(final_inputs, accounts)

    # The pure fold builds a fresh success_record and doesn't carry
    # `:journal_event_id` through (that field is the orchestrator's
    # concern, not the fold's). Re-stamp from the (post-enrichment) input
    # list — there's a 1:1 mapping by `command.id`.
    journal_ids_by_command =
      Map.new(final_inputs, fn input -> {input.command.id, input.journal_event_id} end)

    successes_with_journal_ids =
      Enum.map(fold_plan.successes, fn success ->
        Map.put(
          success,
          :journal_event_id,
          Map.fetch!(journal_ids_by_command, success.command.id)
        )
      end)

    write_plan = %{
      successes: successes_with_journal_ids,
      failures:
        fold_plan.failures ++
          dep_failures ++
          replay_failures ++
          unmappable_failures ++ enrich_failures ++ other_initial_failures,
      merged_accounts: fold_plan.merged_accounts
    }

    case do_write(write_plan, repo, now, grant) do
      {:ok, persisted_failures} ->
        Enum.each(persisted_failures, fn plan ->
          Scheduling.emit_persisted_failure(plan.command, plan.status, plan.error)
        end)

        emit_idempotency_hits(write_plan.failures)

        emit_telemetry(commands, write_plan, attempt)
        {:ok, write_plan}

      {:error, %Ecto.StaleEntryError{} = stale} ->
        max_retries = Application.get_env(:double_entry_ledger, :max_batch_retries, 3)

        if attempt >= max_retries do
          {:error, stale}
        else
          # Re-preload accounts (state has changed under us) and
          # re-run the fold. `now` and initial_failures stay the same.
          write_with_retry(
            command_inputs,
            initial_failures,
            commands,
            grant,
            repo,
            now,
            attempt + 1
          )
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Wrap the writers in a Repo.transaction. Rescue OUTSIDE the transaction
  # so the rollback completes cleanly.
  #
  # StaleEntryError feeds the retry/split logic in `run_batch/2`. Any other
  # DB error the writers raise (`repo.query!` surfaces unique/FK violations
  # as `Postgrex.Error`; changeset-backed writes as `Ecto.ConstraintError`)
  # is converted to `{:error, e}` rather than allowed to crash the batch
  # task — the caller then falls back to per-command processing (plan §8.3),
  # keeping worst-case behaviour no worse than the single-command path.
  #
  # Idempotency keys are written first. A key that appeared after the batch
  # read them (a concurrent single-command write) raises
  # `Ecto.StaleEntryError`, so the retry re-reads the keys and refuses that
  # create or update alone instead of aborting the batch.
  @spec do_write(write_plan(), Ecto.Repo.t(), DateTime.t(), Lease.Grant.t() | nil) ::
          {:ok, [BatchTransactionStoreHelper.planned_failure()]} | {:error, term()}
  defp do_write(write_plan, repo, now, grant) do
    repo.transaction(fn ->
      lease_lock(grant, repo)
      # Account row locks in id order, as every account writer takes them,
      # so a batch cannot deadlock with another writer on the same accounts.
      TransactionStoreHelper.lock_accounts(Map.keys(write_plan.merged_accounts))
      BatchTransactionStoreHelper.write_idempotency_keys(keys_to_take(write_plan), repo)
      BatchTransactionStoreHelper.write_successes(write_plan, repo, now)
      failures = BatchTransactionStoreHelper.write_failures(write_plan.failures, repo, now)
      lease_refresh(grant, repo)
      failures
    end)
    |> case do
      {:ok, persisted_failures} -> {:ok, persisted_failures}
      {:error, reason} -> {:error, reason}
    end
  rescue
    _error in Lease.LostError -> {:error, :lease_lost}
    _error in Lease.BusyError -> {:error, :lease_busy}
    e in Ecto.StaleEntryError -> {:error, e}
    e in [Ecto.ConstraintError, Postgrex.Error] -> {:error, e}
  end

  # One grant fences the whole write, so every command must carry that same
  # grant, and it must be a grant for the command's own ledger: the lease lock
  # fences only the grant's ledger. Each command's grant is resolved through
  # `Lease.grant_for/1`, so any command whose queue row is `:processing` but
  # carries no grant raises there. Grants that are not all identical, or a
  # grant for another ledger, raise `ArgumentError` here, before anything is
  # read or written. The recursive `run_batch/2` calls from
  # `handle_split_or_give_up/3` re-derive it from their own sub-lists.
  #
  # Commands that were never claimed under a lease (the synchronous path) all
  # carry `nil` and the write runs unfenced. A `lease_grant` that is neither a
  # grant nor `nil` is passed through unexamined, so it raises in
  # `lease_lock/2` rather than silently turning the fence off.
  #
  # The messages name commands by id and grants by ledger, owner and token,
  # never by payload.
  @spec batch_grant([Command.t()]) :: Lease.Grant.t() | nil | term()
  defp batch_grant([]), do: nil

  defp batch_grant([%Command{} = head | rest]) do
    grant = Lease.grant_for(head)
    Enum.each(rest, &same_grant!(&1, Lease.grant_for(&1), head, grant))
    Enum.each([head | rest], &own_ledger!(&1, grant))
    grant
  end

  defp same_grant!(_command, grant, _head, grant), do: :ok

  defp same_grant!(command, other, head, grant) do
    raise ArgumentError,
          "a batch must carry one lease grant, but command #{command.id} carries " <>
            "#{describe_grant(other)} while command #{head.id} carries " <>
            describe_grant(grant)
  end

  defp own_ledger!(%Command{instance_id: instance_id}, %Lease.Grant{instance_id: instance_id}),
    do: :ok

  defp own_ledger!(%Command{} = command, %Lease.Grant{} = grant) do
    raise ArgumentError,
          "command #{command.id} is on ledger #{command.instance_id} but carries " <>
            describe_grant(grant)
  end

  defp own_ledger!(_command, _not_a_grant), do: :ok

  defp describe_grant(%Lease.Grant{} = grant) do
    "the grant for ledger #{grant.instance_id} " <>
      "(owner #{grant.owner_id}, fencing token #{grant.fencing_token})"
  end

  defp describe_grant(nil), do: "no grant"
  defp describe_grant(other), do: "a lease_grant of #{inspect(other)}"

  defp lease_lock(%Lease.Grant{} = grant, repo), do: Lease.lock!(grant, repo)
  defp lease_lock(nil, _repo), do: :ok

  defp lease_refresh(%Lease.Grant{} = grant, repo), do: Lease.refresh_locked!(grant, repo)
  defp lease_refresh(nil, _repo), do: :ok

  # ── split-on-exhaustion ──────────────────────────────────────────

  defp handle_split_or_give_up(commands, stale, _repo) when length(commands) <= 1 do
    {:error, stale}
  end

  defp handle_split_or_give_up(commands, _stale, repo) do
    {left, right} = Enum.split(commands, div(length(commands), 2))

    with {:ok, left_result} <- run_batch(left, repo),
         {:ok, right_result} <- run_batch(right, repo) do
      {:ok,
       %{
         successes: left_result.successes ++ right_result.successes,
         failures: left_result.failures ++ right_result.failures
       }}
    end
  end

  # ── summarize: write_plan → public {successes, failures} ─────────

  @spec summarize(write_plan()) :: run_batch_result()
  defp summarize(write_plan) do
    successes =
      Enum.map(write_plan.successes, fn s ->
        %{command_id: s.command.id, transaction_id: s.transaction_id}
      end)

    failures =
      Enum.map(write_plan.failures, fn f ->
        %{command_id: f.command.id, reason: f.reason}
      end)

    %{successes: successes, failures: failures}
  end

  # ── telemetry ────────────────────────────────────────────────────

  defp emit_telemetry(commands, write_plan, attempt) do
    measurements = %{
      batch_size: length(commands),
      success_count: length(write_plan.successes),
      failure_count: length(write_plan.failures),
      retry_count: attempt
    }

    :telemetry.execute([:double_entry_ledger, :batch, :processed], measurements, %{})
  end

  # ── B4: enrich Stage-1 update inputs with existing-transaction data ─

  # For every `:update_transaction` input, look up the existing pending
  # transaction (and its entries/accounts) via a single batched
  # `pending_transaction_lookup` SELECT, then enrich the input map with
  # `:transaction_id`, `:journal_event_id`, `:transition`, and per-entry
  # `:id` + `:old_value`. Inputs that fail a validation (`:create_command_*`,
  # `:idempotency_violation`, `:transaction_not_pending`, `:entry_*`) are
  # diverted to the failure list; surviving update inputs are returned in
  # their original position relative to the create inputs (which pass
  # through unchanged).
  #
  # Re-runs per retry attempt. Failures are recomputed from scratch each
  # attempt — a transaction may have flipped out of `:pending` between
  # attempts, demoting a candidate-success to `:transaction_not_pending`.
  #
  # An update with no lookup row is checked against the journal events (see
  # `load_finalized_triples/4`): its transaction may be posted or archived,
  # which is `:transaction_not_pending` too, not a missing create.
  @spec enrich_updates_with_existing(
          [command_input()],
          MapSet.t({Ecto.UUID.t(), binary()}),
          Ecto.Repo.t()
        ) :: {[command_input()], [failure_record()]}
  defp enrich_updates_with_existing(command_inputs, existing_keys, repo) do
    updates = Enum.filter(command_inputs, &(Map.get(&1, :action) == :update_transaction))

    case updates do
      [] ->
        {command_inputs, []}

      _ ->
        {enriched_by_cmd_id, failures} = build_enriched_map(updates, existing_keys, repo)
        {merge_enriched_into_inputs(command_inputs, enriched_by_cmd_id), failures}
    end
  end

  # Load every update target's lookup row in one SELECT (and, when an update
  # has none, the posted or archived transactions in one more), then reduce
  # over the updates, checking each against the batch's existing idempotency
  # keys, to produce a `cmd.id => enriched_input` map plus a list of
  # per-update failures (lookup-not-found, replayed keys, validation errors).
  @spec build_enriched_map(
          [command_input()],
          MapSet.t({Ecto.UUID.t(), binary()}),
          Ecto.Repo.t()
        ) :: {%{Ecto.UUID.t() => command_input()}, [failure_record()]}
  defp build_enriched_map(updates, existing_keys, repo) do
    lookups_by_triple = load_lookups_batched(updates, repo)
    finalized_triples = load_finalized_triples(updates, lookups_by_triple, existing_keys, repo)

    {enriched_map, fails_rev} =
      Enum.reduce(updates, {%{}, []}, fn input, acc ->
        enrich_one(input, lookups_by_triple, finalized_triples, existing_keys, acc)
      end)

    {enriched_map, Enum.reverse(fails_rev)}
  end

  # Per-update step: look up the existing tx, check the create command
  # and the update's idempotency key, validate the tx state, pair entries
  # to existing ones, and assemble the Stage-2 input. `with` keeps the
  # success path linear and routes every refusal to the failure branch.
  #
  # The order mirrors `UpdateTransactionCommand.build_transaction/4`: an
  # update whose create is not processed yet waits before its key is checked
  # (the key is already loaded, but a key never refuses a waiting update);
  # once the create is settled the key is checked first, so a replay is
  # refused whether its create is processed, missing, or dead-lettered, and
  # whether its transaction is still pending or not.
  defp enrich_one(
         input,
         lookups_by_triple,
         finalized_triples,
         existing_keys,
         {enriched_map, fails}
       ) do
    cmd = input.command

    with lookup <- Map.get(lookups_by_triple, triple_for(cmd)),
         :ok <- await_create(lookup),
         :ok <- refuse_replay(cmd, existing_keys),
         :ok <- refuse_finalized(cmd, finalized_triples),
         :ok <- require_create(lookup),
         {:ok, input} <- pre_validate(input, lookup),
         {:ok, enriched} <- pair_and_build(input, lookup) do
      {Map.put(enriched_map, cmd.id, enriched), fails}
    else
      {:error, reason} ->
        {enriched_map, [failure(cmd, reason) | fails]}

      {:error, reason, next_retry_after} ->
        {enriched_map, [failure(cmd, reason, next_retry_after) | fails]}
    end
  end

  # Preserve claim order: keep creates pass-through, swap each update
  # for its enriched version in-place, drop updates that failed
  # enrichment (already recorded in failures). The fold and the BHE-CTE
  # both iterate this list in order, so claim order is what serializes
  # the per-entry `account_after` snapshots — matching legacy serial
  # semantics for mixed batches.
  @spec merge_enriched_into_inputs([command_input()], %{Ecto.UUID.t() => command_input()}) ::
          [command_input()]
  defp merge_enriched_into_inputs(command_inputs, enriched_map) do
    Enum.flat_map(command_inputs, fn input ->
      case Map.get(input, :action) do
        :update_transaction -> List.wrap(Map.get(enriched_map, input.command.id))
        _ -> [input]
      end
    end)
  end

  # Single batched SELECT loading every update target via the lookup
  # table. Each row carries the original create's command (with its
  # queue item) and the existing transaction (with its entries and
  # their accounts). Returned as a map indexed by
  # `{instance_id, source, source_idempk}` for O(1) lookup by the
  # per-update validator.
  @spec load_lookups_batched([command_input()], Ecto.Repo.t()) ::
          %{{Ecto.UUID.t(), String.t(), String.t()} => PendingTransactionLookup.t()}
  defp load_lookups_batched(updates, repo) do
    triples = Enum.map(updates, &triple_for(&1.command))

    where_clause =
      Enum.reduce(triples, false, fn {iid, src, sidempk}, acc ->
        dynamic(
          [ptl],
          (ptl.instance_id == ^iid and ptl.source == ^src and ptl.source_idempk == ^sidempk) or
            ^acc
        )
      end)

    repo.all(
      from(ptl in PendingTransactionLookup,
        prefix: ^@schema_prefix,
        where: ^where_clause,
        preload: [command: :command_queue_item, transaction: [entries: :account]]
      )
    )
    |> Map.new(fn lookup ->
      {{lookup.instance_id, lookup.source, lookup.source_idempk}, lookup}
    end)
  end

  # The triples of the updates that have no lookup row but whose create's
  # journal event links a posted or archived transaction. The lookup row is
  # deleted when a transaction leaves `:pending`, and a transaction created
  # as posted never has one, so "no row" alone cannot tell a final
  # transaction from a create that never existed.
  #
  # One SELECT for the whole batch, and none when every update has a lookup
  # row. A replayed update is left out: its key refuses it first.
  # `MapSet.new/1` is called once, as in `load_existing_keys/2`.
  @spec load_finalized_triples(
          [command_input()],
          %{{Ecto.UUID.t(), String.t(), String.t()} => PendingTransactionLookup.t()},
          MapSet.t({Ecto.UUID.t(), binary()}),
          Ecto.Repo.t()
        ) :: MapSet.t({Ecto.UUID.t(), String.t(), String.t()})
  defp load_finalized_triples(updates, lookups_by_triple, existing_keys, repo) do
    updates
    |> Enum.map(& &1.command)
    |> Enum.reject(&MapSet.member?(existing_keys, idempotency_key(&1)))
    |> Enum.map(&triple_for/1)
    |> Enum.reject(&Map.has_key?(lookups_by_triple, &1))
    |> Enum.uniq()
    |> select_finalized_triples(repo)
    |> MapSet.new()
  end

  # No update without a lookup row, no query. The filter matches the
  # expression index `idx_journal_events_create_transaction_triple_expr`.
  @spec select_finalized_triples([{Ecto.UUID.t(), String.t(), String.t()}], Ecto.Repo.t()) ::
          [{Ecto.UUID.t(), String.t(), String.t()}]
  defp select_finalized_triples([], _repo), do: []

  defp select_finalized_triples(triples, repo) do
    where_clause =
      Enum.reduce(triples, false, fn {iid, src, sidempk}, acc ->
        dynamic(
          [je],
          (je.instance_id == ^iid and
             fragment("(?->>'action') = 'create_transaction'", je.command_map) and
             fragment("(?->>'source') = ?", je.command_map, ^src) and
             fragment("(?->>'source_idempk') = ?", je.command_map, ^sidempk)) or ^acc
        )
      end)

    repo.all(
      from(je in JournalEvent,
        prefix: ^@schema_prefix,
        join: t in assoc(je, :transaction),
        where: ^where_clause,
        where: t.status in [:posted, :archived],
        select:
          {je.instance_id, fragment("?->>'source'", je.command_map),
           fragment("?->>'source_idempk'", je.command_map)}
      )
    )
  end

  # An update whose create command exists but is neither processed nor
  # dead-lettered waits for it. A missing lookup row or create command, or
  # a settled create, passes on to the key check.
  defp await_create(%{command: %{command_queue_item: %{status: status} = queue_item}})
       when status not in [:processed, :dead_letter] do
    {:error, :create_command_not_processed, queue_item.next_retry_after}
  end

  defp await_create(_lookup), do: :ok

  # The create is settled, so an existing key means this update was already
  # applied (or dead-lettered) by an earlier batch or the single-command path.
  defp refuse_replay(cmd, existing_keys) do
    if MapSet.member?(existing_keys, idempotency_key(cmd)),
      do: {:error, :idempotency_violation},
      else: :ok
  end

  # The update has no lookup row, but its transaction exists and is posted
  # or archived: it is final, so the update is rejected, not "create not
  # found".
  defp refuse_finalized(cmd, finalized_triples) do
    if MapSet.member?(finalized_triples, triple_for(cmd)),
      do: {:error, :transaction_not_pending},
      else: :ok
  end

  defp require_create(nil), do: {:error, :create_command_not_found}
  defp require_create(%{command: nil}), do: {:error, :create_command_not_found}

  defp require_create(%{command: %{command_queue_item: %{status: :dead_letter}}}),
    do: {:error, :create_command_in_dead_letter}

  defp require_create(_lookup), do: :ok

  # Validate the target-transaction state, then rehydrate the input's
  # `:entries` from the existing transaction when the transformer
  # stripped them. Updates with status `:archived` (or `:posted` with no
  # payload entries) arrive with `input.entries == []` because the schema
  # layer strips entries in those cases; `effective_entries/2`
  # reconstructs them so the fold can apply the transition (for
  # `:archived` the new value defaults to the existing one, which is what
  # reverse_pending consumes).
  defp pre_validate(input, lookup) do
    tx = lookup.transaction

    if is_nil(tx) or tx.status != :pending do
      {:error, :transaction_not_pending}
    else
      {:ok, %{input | entries: effective_entries(input.entries, tx.entries)}}
    end
  end

  # One SELECT for the idempotency keys of the given commands' inputs or
  # failures. Returns the `{instance_id, key_hash}` pairs that already exist.
  # `MapSet.new/1` is called once: building the empty set in a separate
  # clause gives dialyzer two MapSet representations that break the opaque
  # contract.
  @spec load_existing_keys([command_input() | failure_record()], Ecto.Repo.t()) ::
          MapSet.t({Ecto.UUID.t(), binary()})
  defp load_existing_keys(command_inputs, repo) do
    command_inputs |> select_existing_keys(repo) |> MapSet.new()
  end

  # No commands, no query.
  @spec select_existing_keys([command_input() | failure_record()], Ecto.Repo.t()) ::
          [{Ecto.UUID.t(), binary()}]
  defp select_existing_keys([], _repo), do: []

  defp select_existing_keys(command_inputs, repo) do
    keys = Enum.map(command_inputs, &idempotency_key(&1.command))
    instance_ids = keys |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    key_hashes = Enum.map(keys, &elem(&1, 1))

    repo.all(
      from(k in IdempotencyKey,
        prefix: ^@schema_prefix,
        where: k.instance_id in ^instance_ids and k.key_hash in ^key_hashes,
        select: {k.instance_id, k.key_hash}
      )
    )
  end

  # A create whose key already exists was applied by an earlier batch or
  # the single-command path: refuse it, as the single path's key insert does.
  @spec refuse_replayed_creates([command_input()], MapSet.t({Ecto.UUID.t(), binary()})) ::
          {[command_input()], [failure_record()]}
  defp refuse_replayed_creates(command_inputs, existing_keys) do
    {replays, kept} = Enum.split_with(command_inputs, &replayed_create?(&1, existing_keys))
    {kept, Enum.map(replays, &failure(&1.command, :idempotency_violation))}
  end

  defp replayed_create?(%{action: :create_transaction, command: cmd}, existing_keys),
    do: MapSet.member?(existing_keys, idempotency_key(cmd))

  defp replayed_create?(_input, _existing_keys), do: false

  # A command the transformer could not map. A create with no entries is not
  # one: the single-command path rejects it as a validation failure.
  @spec unmappable?(failure_record()) :: boolean()
  defp unmappable?(%{reason: {:transformer_error, reason}}), do: reason != :no_entries_provided
  defp unmappable?(_failure), do: false

  # Unmappable commands settle as if the batch ran one command after another
  # in claim order on the single-command path, which commits an unmappable
  # command's key with its dead letter. One whose key exists is a replay and
  # is refused. Of the commands left on one key (mapped or not), only the
  # first in claim order is kept: a later one waits with
  # `{:duplicate_in_batch, first_command_id}`, since the first's key is not
  # committed yet. A kept unmappable command keeps its
  # `{:transformer_error, _}` failure, which dead-letters it and takes its key
  # in the write. Runs after `refuse_replayed_creates/2`, so no mapped create
  # left in `command_inputs` has an existing key; a mapped update's existing
  # key is checked in enrichment, once its create is settled.
  @spec settle_unmappable(
          [command_input()],
          [failure_record()],
          MapSet.t({Ecto.UUID.t(), binary()}),
          [Command.t()]
        ) :: {[command_input()], [failure_record()]}
  defp settle_unmappable(command_inputs, [], _existing_keys, _commands),
    do: {command_inputs, []}

  defp settle_unmappable(command_inputs, unmappable, existing_keys, commands) do
    {replayed, fresh} =
      Enum.split_with(unmappable, &MapSet.member?(existing_keys, idempotency_key(&1.command)))

    position = commands |> Enum.with_index() |> Map.new(fn {cmd, i} -> {cmd.id, i} end)

    first_by_key =
      (command_inputs ++ fresh)
      |> Enum.map(& &1.command)
      |> Enum.sort_by(&Map.fetch!(position, &1.id))
      |> Enum.reduce(%{}, fn cmd, acc -> Map.put_new(acc, idempotency_key(cmd), cmd.id) end)

    first? = fn cmd -> Map.fetch!(first_by_key, idempotency_key(cmd)) == cmd.id end

    {kept, waiting_inputs} = Enum.split_with(command_inputs, &first?.(&1.command))
    {dead_lettered, waiting_unmappable} = Enum.split_with(fresh, &first?.(&1.command))

    refusals = Enum.map(replayed, &failure(&1.command, :idempotency_violation))

    waits =
      Enum.map(waiting_unmappable ++ waiting_inputs, fn %{command: cmd} ->
        failure(cmd, {:duplicate_in_batch, Map.fetch!(first_by_key, idempotency_key(cmd))})
      end)

    {kept, dead_lettered ++ refusals ++ waits}
  end

  # The keys this write takes: every applied create and update, every
  # update dead-lettered because its create is missing or dead-lettered, and
  # every unmappable command dead-lettered by the write. Waiting, refused, and
  # otherwise failed commands take none (see the moduledoc for how this
  # mirrors the single-command path).
  @spec keys_to_take(write_plan()) :: [{Ecto.UUID.t(), binary()}]
  defp keys_to_take(write_plan) do
    applied = for %{command: cmd} <- write_plan.successes, do: cmd

    dead_lettered =
      for %{reason: reason, command: cmd} <- write_plan.failures,
          reason in [:create_command_not_found, :create_command_in_dead_letter],
          do: cmd

    unmappable =
      for failure <- write_plan.failures, unmappable?(failure), do: failure.command

    Enum.map(applied ++ dead_lettered ++ unmappable, &idempotency_key/1)
  end

  # `{instance_id, key_hash}` of a create or update command, hashed exactly
  # as the single-command path's `IdempotencyKey.changeset/2` insert.
  @spec idempotency_key(Command.t()) :: {Ecto.UUID.t(), binary()}
  defp idempotency_key(%Command{instance_id: instance_id, command_map: command_map}) do
    key_hash =
      instance_id
      |> IdempotencyKey.changeset(command_map)
      |> Ecto.Changeset.fetch_change!(:key_hash)

    {instance_id, key_hash}
  end

  # Match new entries to existing entries by account_id (per-pair
  # type-equality is enforced inside `pair_entries/2`) and assemble
  # the Stage-2 input on success.
  defp pair_and_build(input, lookup) do
    existing_entries = lookup.transaction.entries

    if length(input.entries) != length(existing_entries) do
      {:error, :entry_count_mismatch}
    else
      with {:ok, paired} <- pair_entries(input.entries, existing_entries) do
        {:ok, build_enriched_input(input, lookup, paired)}
      end
    end
  end

  defp effective_entries([], existing_entries) do
    Enum.map(existing_entries, fn e ->
      %{account_id: e.account_id, type: e.type, value: e.value}
    end)
  end

  defp effective_entries(payload_entries, _existing_entries), do: payload_entries

  # Pair each new-payload entry with exactly one existing entry by
  # `account_id`. Halts on the first mismatch (account or type).
  @spec pair_entries([entry()], [Entry.t() | map()]) ::
          {:ok, [{entry(), Entry.t() | map()}]}
          | {:error, :entry_account_mismatch | :entry_type_changed}
  defp pair_entries(new_entries, existing_entries) do
    existing_by_account_id = Map.new(existing_entries, &{&1.account_id, &1})

    result =
      Enum.reduce_while(new_entries, {:ok, []}, fn new_entry, {:ok, acc} ->
        case pair_entry(existing_by_account_id, new_entry) do
          {:ok, existing} -> {:cont, {:ok, [{new_entry, existing} | acc]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    case result do
      {:ok, paired_rev} -> {:ok, Enum.reverse(paired_rev)}
      err -> err
    end
  end

  defp pair_entry(existing_by_account_id, new_entry) do
    new_type = new_entry.type

    case Map.fetch(existing_by_account_id, new_entry.account_id) do
      {:ok, %{type: ^new_type} = existing} -> {:ok, existing}
      {:ok, _existing} -> {:error, :entry_type_changed}
      :error -> {:error, :entry_account_mismatch}
    end
  end

  # All checks passed — produce the Stage-2 enriched command_input the
  # fold + writer expect.
  defp build_enriched_input(input, lookup, paired_entries) do
    transition =
      case input.status do
        :posted -> :pending_to_posted
        :pending -> :pending_to_pending
        :archived -> :pending_to_archived
      end

    enriched_entries =
      Enum.map(paired_entries, fn {new_entry, existing} ->
        new_entry
        |> Map.put(:id, existing.id)
        |> Map.put(:old_value, existing.value)
      end)

    Map.merge(input, %{
      transaction_id: lookup.transaction.id,
      journal_event_id: Ecto.UUID.generate(),
      transition: transition,
      entries: enriched_entries
    })
  end

  # ── B4: same-batch dependency detection ─────────────────────────────

  # Group enriched command_inputs by `(instance_id, source, source_idempk)`.
  # For each group:
  #   * single entry → pass through.
  #   * create + 1+ updates → keep the first create, fail every update with
  #     `{:create_pending_in_batch, create_command_id}` (update can't see
  #     the still-uncommitted create's transaction yet) and every later
  #     create with `{:duplicate_in_batch, first_command_id}`.
  #   * 2+ updates, no create → keep the first update, fail the rest with
  #     `{:duplicate_update_in_batch, first_command_id}` (avoid
  #     double-reversal on the same target transaction).
  #   * 2+ creates, no update → keep the first create, fail the rest with
  #     `{:duplicate_in_batch, first_command_id}`. Creates on one triple
  #     share one idempotency key, so every later one replays the first;
  #     it waits rather than being refused, since the first may still fail
  #     and take no key. Its retry, after this batch commits, is refused by
  #     the first's key or applied. Nothing at write time would catch them:
  #     posted creates write no lookup row.
  #
  # Idempotent across retries (operates only on static command_input
  # triples). Returns `{kept_inputs_in_original_order, failures}`.
  @spec same_batch_dependency([command_input()]) :: {[command_input()], [failure_record()]}
  defp same_batch_dependency(command_inputs) do
    by_triple =
      Enum.reduce(command_inputs, %{}, fn input, acc ->
        Map.update(acc, triple_for(input.command), [input], &[input | &1])
      end)

    {keep_ids, dep_failures} =
      Enum.reduce(by_triple, {MapSet.new(), []}, fn {_triple, group_rev}, acc ->
        group_rev
        |> Enum.reverse()
        |> classify_group()
        |> apply_group_classification(acc)
      end)

    kept = Enum.filter(command_inputs, &MapSet.member?(keep_ids, &1.command.id))
    {kept, Enum.reverse(dep_failures)}
  end

  # Tag a same-triple group by its shape. The handler clauses of
  # `apply_group_classification/2` decide what to keep and which
  # failures to record.
  @spec classify_group([command_input(), ...]) ::
          {:single, command_input()}
          | {:create_collision, [command_input(), ...], [command_input(), ...]}
          | {:duplicate_updates, [command_input(), ...]}
          | {:creates_only, [command_input(), ...]}
  defp classify_group([single]), do: {:single, single}

  defp classify_group(group) do
    {creates, updates} =
      Enum.split_with(group, &(Map.get(&1, :action) == :create_transaction))

    cond do
      creates != [] and updates != [] -> {:create_collision, creates, updates}
      length(updates) > 1 -> {:duplicate_updates, updates}
      true -> {:creates_only, creates}
    end
  end

  defp apply_group_classification({:single, input}, {keep_set, fails}) do
    {MapSet.put(keep_set, input.command.id), fails}
  end

  defp apply_group_classification(
         {:create_collision, [first_create | _] = creates, updates},
         {keep_set, fails}
       ) do
    update_fails =
      Enum.map(updates, fn input ->
        failure(input.command, {:create_pending_in_batch, first_create.command.id})
      end)

    {MapSet.put(keep_set, first_create.command.id),
     update_fails ++ replayed_create_failures(creates) ++ fails}
  end

  defp apply_group_classification(
         {:duplicate_updates, [first_update | rest]},
         {keep_set, fails}
       ) do
    update_fails =
      Enum.map(rest, fn input ->
        failure(input.command, {:duplicate_update_in_batch, first_update.command.id})
      end)

    {MapSet.put(keep_set, first_update.command.id), update_fails ++ fails}
  end

  # All creates share the same triple, no updates. Keep the first.
  defp apply_group_classification(
         {:creates_only, [first_create | _] = creates},
         {keep_set, fails}
       ) do
    {MapSet.put(keep_set, first_create.command.id), replayed_create_failures(creates) ++ fails}
  end

  # Every create after the first in a same-triple group replays its key and
  # waits for the first to commit.
  defp replayed_create_failures([first | replays]) do
    Enum.map(replays, &failure(&1.command, {:duplicate_in_batch, first.command.id}))
  end

  defp failure(%Command{} = cmd, reason), do: %{command: cmd, reason: reason}

  defp failure(%Command{} = cmd, reason, next_retry_after) do
    %{command: cmd, reason: reason, next_retry_after: next_retry_after}
  end

  # The unique key the lookup table is indexed by — used wherever B4
  # groups, looks up, or compares commands by their idempotency identity.
  @spec triple_for(Command.t()) :: {Ecto.UUID.t(), String.t(), String.t()}
  defp triple_for(%Command{
         instance_id: iid,
         command_map: %{source: src, source_idempk: sidempk}
       }),
       do: {iid, src, sidempk}
end
