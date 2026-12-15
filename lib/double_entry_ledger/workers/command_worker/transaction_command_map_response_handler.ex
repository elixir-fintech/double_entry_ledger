defmodule DoubleEntryLedger.Workers.CommandWorker.TransactionCommandMapResponseHandler do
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

  import DoubleEntryLedger.CommandQueue.Scheduling, only: [build_schedule_retry_with_reason: 3]

  import DoubleEntryLedger.Command.TransferErrors,
    only: [
      from_command_to_command_map: 2,
      from_transaction_to_command_map_payload: 2,
      from_idempotency_key_to_command_map: 2
    ]

  alias DoubleEntryLedger.Command.{IdempotencyKey, TransactionCommandMap}
  alias DoubleEntryLedger.Occ.Occable
  alias Ecto.{Changeset, Multi}

  alias DoubleEntryLedger.{Command, Telemetry, Transaction}
  alias DoubleEntryLedger.Workers.CommandWorker

  @doc """
  Default response handler for functions that operate on a TransactionCommandMap.

  Returns:
  - `{:ok, transaction, event}` on success
  - `{:error, changeset}` when either the event or transaction changeset fails,
    with errors mapped onto an event map changeset
  - `{:error, message}` for other failures
  """
  @spec default_response_handler(
          {:ok, map()} | {:error, :atom, any(), map()},
          TransactionCommandMap.t()
        ) ::
          CommandWorker.success_tuple()
          | {:error, Changeset.t(TransactionCommandMap.t()) | String.t()}
  def default_response_handler(
        response,
        %TransactionCommandMap{} = command_map
      ) do
    case response do
      {:ok, %{transaction: transaction, command_success: event}} ->
        info("Processed successfully", event, transaction)
        Telemetry.emit_transaction(transaction, command_map.trace_context)

        {:ok, transaction, event}

      {:error, :idempotency, %Changeset{data: %IdempotencyKey{}} = changeset, _} ->
        error("Idempotency violation", command_map, changeset)

        Telemetry.command_idempotency_hit(%{
          action: command_map.action,
          instance_id: Changeset.get_field(changeset, :instance_id),
          source: command_map.source,
          source_idempk: command_map.source_idempk,
          trace_context: command_map.trace_context
        })

        {:error, from_idempotency_key_to_command_map(command_map, changeset)}

      {:error, :input_command_map_error, %Changeset{data: %TransactionCommandMap{}} = changeset,
       _} ->
        error("Input command map error", command_map, changeset)

        {:error, changeset}

      {:error, :new_command, %Changeset{data: %Command{}} = event_changeset, _steps_so_far} ->
        warn("Command changeset failed", command_map, event_changeset)

        {:error, from_command_to_command_map(command_map, event_changeset)}

      {:error, :transaction, %Changeset{data: %Transaction{}} = trx_changeset, _steps_so_far} ->
        warn("Transaction changeset failed", command_map, trx_changeset)

        {:error, from_transaction_to_command_map_payload(command_map, trx_changeset)}

      {:error, step, error, _steps_so_far} ->
        {:ok, message} = error("Step :#{step} failed.", command_map, error)

        {:error, "#{message} #{inspect(error)}"}
    end
  end

  @doc """
  Handles errors that occur during transaction map conversion.

  Returns an `Ecto.Multi` containing a single `Multi.error/3` step whose changeset
  carries the error, so the transaction rolls back and nothing is persisted.

  ## Parameters

    - `occable_item`: The event map being processed.
    - `error`: The error encountered during transaction map conversion.
    - `repo`: The Ecto repository (unused).

  ## Returns

    - An `Ecto.Multi` carrying `Multi.error/3` with a `TransactionCommandMap` changeset.
  """
  def handle_transaction_map_error(command_map, error, _repo) do
    command_map_changeset =
      command_map
      |> TransactionCommandMap.changeset(%{})
      |> Changeset.add_error(:input_command_map, to_string(error))

    Multi.new()
    |> Multi.error(:input_command_map_error, command_map_changeset)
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
