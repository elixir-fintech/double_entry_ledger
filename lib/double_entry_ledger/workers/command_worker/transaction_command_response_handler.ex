defmodule DoubleEntryLedger.Workers.CommandWorker.TransactionCommandResponseHandler do
  @moduledoc """
  Specialized error handling for the event processing pipeline in the double-entry ledger system.

  This module provides utilities for processing, transforming, and propagating errors that occur
  during event processing. It handles error mapping between different data structures
  (transactions, events, event maps) while maintaining detailed error context.

  Key responsibilities:
  - Transfer validation errors from event/transaction changesets to event map changesets
  - Maintain error context and traceability for audit and troubleshooting
  - Build structured error responses for client consumption and retry logic

  Examples

      # Map event validation errors to an event map changeset
      iex> default_response_handler(
      ...>   {:error, :new_command, event_changeset, %{}},
      ...>   command_map,
      ...>   "MyWorker"
      ...> )
      {:error, %Ecto.Changeset{data: %DoubleEntryLedger.Command.TransactionCommandMap{}}}

      # Map transaction validation errors to an event map changeset
      iex> default_response_handler(
      ...>   {:error, :transaction, trx_changeset, %{}},
      ...>   command_map,
      ...>   "MyWorker"
      ...> )
      {:error, %Ecto.Changeset{data: %DoubleEntryLedger.Command.TransactionCommandMap{}}}
  """
  require Logger
  use DoubleEntryLedger.Logger

  import DoubleEntryLedger.CommandQueue.Scheduling,
    only: [
      build_schedule_retry_with_reason: 3,
      schedule_retry_with_reason: 3,
      build_mark_as_dead_letter: 2,
      mark_as_dead_letter: 2
    ]

  alias DoubleEntryLedger.Occ.Occable
  alias Ecto.{Changeset, Multi}

  alias DoubleEntryLedger.{Command, Telemetry}
  alias DoubleEntryLedger.Command.IdempotencyKey
  alias DoubleEntryLedger.CommandQueue.Scheduling
  alias DoubleEntryLedger.Workers.CommandWorker

  @doc """
  Default response handler when starting from a stored Command.

  Returns:
  - `{:ok, transaction, event}` on success
  - `{:error, event}` when the event pipeline returns a structured failure
  - dead-letters the command for a transaction changeset failure or an
    idempotency violation (its key already exists)
  - schedules a retry and returns `{:error, message}` for other failures
  """
  @spec default_response_handler(
          {:ok, map()} | {:error, :atom, any(), map()},
          Command.t()
        ) ::
          CommandWorker.success_tuple() | {:error, Command.t() | Changeset.t()}
  def default_response_handler(response, %Command{} = original_event) do
    case response do
      {:ok, %{command_success: event, transaction: transaction}} ->
        info("Processed successfully", event, transaction)
        Telemetry.emit_transaction(transaction, original_event.trace_context)

        {:ok, transaction, event}

      {:ok, %{command_failure: event}} ->
        Scheduling.persisted_failure(event)

      {:error, :transaction, changeset, _} ->
        {:ok, message} = warn("Transaction changeset failed", original_event, changeset)
        mark_as_dead_letter(original_event, message)

      # A key conflict only happens against a committed key, and keys are
      # never deleted: a retry would be refused again.
      {:error, :idempotency, %Changeset{data: %IdempotencyKey{}} = changeset, _} ->
        {:ok, message} = warn("Idempotency violation", original_event, changeset)

        original_event
        |> mark_as_dead_letter(message)
        |> report_idempotency_hit()

      {:error, step, error, _} ->
        {:ok, message} = error("Step :#{step} failed.", original_event, error)

        schedule_retry_with_reason(original_event, message, :failed)
    end
  end

  # Reported once the dead letter has committed, like its dead-letter
  # event: a write that rolled back leaves the duplicate to be caught again.
  defp report_idempotency_hit({:error, %Command{} = command} = result) do
    Telemetry.command_idempotency_hit(
      command.command_map,
      command.instance_id,
      command.trace_context
    )

    result
  end

  defp report_idempotency_hit(result), do: result

  @doc """
  Handles errors that occur during transaction map conversion.

  Marks the command_queue_item as dead_letter

  ## Parameters

    - `occable_item`: The event being processed.
    - `error`: The error encountered during transaction map conversion.
    - `repo`: The Ecto repository (unused).

  ## Returns

    - An `Ecto.Multi` that updates the event with error information.
  """
  @spec handle_transaction_map_error(Command.t(), any(), Ecto.Repo.t()) :: Multi.t()
  def handle_transaction_map_error(event, error, _repo) do
    Multi.update(Multi.new(), :command_failure, fn _ ->
      build_mark_as_dead_letter(event, error)
    end)
  end

  @doc """
  Handles the case when OCC retries are exhausted.

  Schedules a retry for the given occable item, marking it as OCC timeout.

  ## Parameters

    - `occable_item`: The event or event map being processed.
    - `repo`: The Ecto repository (unused).

  ## Returns

    - An `Ecto.Multi` that updates the event as dead letter or timed out.
  """
  @spec handle_occ_final_timeout(Occable.t(), Ecto.Repo.t()) :: Multi.t()
  def handle_occ_final_timeout(occable_item, _repo) do
    Multi.update(Multi.new(), :command_failure, fn _ ->
      build_schedule_retry_with_reason(
        occable_item,
        nil,
        :occ_timeout
      )
    end)
  end
end
