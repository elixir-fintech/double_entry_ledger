defmodule DoubleEntryLedger.Workers.CommandWorker.UpdateTransactionCommand do
  @moduledoc """
  Processes update (transaction) events in the double-entry ledger system.

  This module handles the complete lifecycle of update events, which modify existing
  transactions in the ledger system. It implements optimistic concurrency control (OCC)
  to handle potential conflicts when multiple processes attempt to update the same
  transaction.

  ## Workflow

    1. Retrieves the original transaction created by a creation event.
    2. Applies modifications specified in the update event.
    3. Handles potential conflicts using retry mechanisms.
    4. Updates the event status based on the operation result.

  ## Error Handling

  Comprehensive error handling is provided for:
    - Pending create events (update attempted before create is complete)
    - Optimistic concurrency failures (OCC conflicts)
    - General processing errors

  ## Main Functions

    * `process/2` — Entry point for processing an update event.
    * `build_transaction/4` — Constructs the Ecto.Multi for transaction update.
    * `handle_build_transaction/3` — Adds event update or error handling steps to the Multi.
    * `handle_transaction_map_error/3` — Handles errors in transaction map conversion.
    * `handle_occ_final_timeout/2` — Handles OCC retry exhaustion.
  """

  use DoubleEntryLedger.Occ.Processor

  alias Ecto.Multi

  alias DoubleEntryLedger.{Command, JournalEvent}
  alias DoubleEntryLedger.Command.IdempotencyKey
  alias DoubleEntryLedger.Repo.Proxy, as: Repo

  alias DoubleEntryLedger.Stores.{CommandStoreHelper, TransactionStoreHelper}

  alias DoubleEntryLedger.Workers.CommandWorker
  alias DoubleEntryLedger.Workers.CommandWorker.UpdateCommandError
  import DoubleEntryLedger.CommandQueue.Scheduling

  alias DoubleEntryLedger.Workers.CommandWorker.TransactionCommandResponseHandler

  import DoubleEntryLedger.Workers.CommandWorker.TransactionCommandResponseHandler,
    only: [default_response_handler: 2]

  @impl true
  @doc """
  Handles errors that occur when converting event data to a transaction map.

  Inserts the update's idempotency key, then dead-letters the command through
  `DoubleEntryLedger.Workers.CommandWorker.TransactionCommandResponseHandler.handle_transaction_map_error/3`.
  The key refuses a re-send of the same unmappable update; a corrected update
  is sent with a fresh `update_idempk`.

  ## Parameters

    - `command`: The command being processed.
    - `error`: The error encountered during transaction map conversion.
    - `repo`: The Ecto repository.

  ## Returns

    - An `Ecto.Multi` that inserts the key and updates the command with error information.
  """
  def handle_transaction_map_error(
        %Command{instance_id: instance_id, command_map: command_map} = command,
        error,
        repo
      ) do
    Multi.new()
    |> Multi.insert(:idempotency, IdempotencyKey.changeset(instance_id, command_map))
    |> Multi.append(
      TransactionCommandResponseHandler.handle_transaction_map_error(command, error, repo)
    )
  end

  @impl true
  @doc """
  Handles the case when OCC retries are exhausted.

  Delegates to `DoubleEntryLedger.Workers.CommandWorker.TransactionCommandResponseHandler.handle_occ_final_timeout/2`.

  ## Parameters

    - `command_map`: The event being processed.
    - `repo`: The Ecto repository.

  ## Returns

    - An `Ecto.Multi` that updates the event as dead letter or timed out.
  """
  defdelegate handle_occ_final_timeout(command_map, repo),
    to: DoubleEntryLedger.Workers.CommandWorker.TransactionCommandResponseHandler,
    as: :handle_occ_final_timeout

  @doc """
  Processes an update event by modifying the corresponding transaction.

  This function serves as the main entry point for processing update events.
  It utilizes optimistic concurrency control with retry logic to handle
  potential conflicts when multiple processes attempt to update the same
  transaction simultaneously.

  ## Parameters

    - `event`: The `%Command{}` struct with action `:update` to process.
    - `repo`: The Ecto repo to use for database operations (defaults to `Repo`).

  ## Returns

    - `{:ok, transaction, event}`: Successfully processed the update event.
    - `{:error, event}`: Failed to process the event, with the event containing error details.
    - `{:error, changeset}`: Failed to update the event status, with changeset containing validation errors.
    - `{:error, reason}`: Failed to process the event, with reason explaining the failure.

  ## Error Handling

    - Handles create events that are still pending.
    - Handles optimistic concurrency conflicts with retries.
    - Properly marks events as failed with meaningful error messages.
  """
  @spec process(Command.t(), Ecto.Repo.t()) ::
          CommandWorker.success_tuple() | CommandWorker.error_tuple()
  def process(
        %Command{command_map: %{action: :update_transaction}} = original_event,
        repo \\ Repo
      ) do
    process_with_retry(original_event, repo)
    |> default_response_handler(original_event)
  end

  @impl true
  @doc """
  Builds a multi-step transaction for updating a transaction record.

  This function implements the OCC.Processor behavior by constructing an
  Ecto.Multi that:

    1. Retrieves the original transaction created by a creation event.
    2. Inserts the update's idempotency key, unless the create command is not
       processed yet: the update then waits, and a key committed with that
       wait would refuse its own retry.
    3. Updates the transaction with the new attributes.
    4. Marks the update event as processed.

  ## Parameters

    - `event`: The update event being processed.
    - `attr`: The attributes to apply to the transaction.
    - `instance_id`: UUID of the ledger instance.
    - `repo`: The Ecto repo to use for database operations.

  ## Returns

    - An `Ecto.Multi` struct with named operations for transaction processing.
  """
  def build_transaction(
        %Command{command_map: command_map, instance_id: instance_id} = event,
        attr,
        _instance_id,
        repo
      ) do
    Multi.new()
    |> CommandStoreHelper.build_get_create_transaction_command_transaction(
      :get_create_command_transaction,
      event
    )
    |> Multi.merge(fn
      %{
        get_create_command_transaction:
          {:error, %UpdateCommandError{reason: :create_command_not_processed} = exception}
      } ->
        Multi.put(Multi.new(), :get_create_transaction_event_error, exception)

      %{get_create_command_transaction: {:error, %UpdateCommandError{} = exception}} ->
        Multi.new()
        |> Multi.insert(:idempotency, IdempotencyKey.changeset(instance_id, command_map))
        |> Multi.put(:get_create_transaction_event_error, exception)

      %{get_create_command_transaction: create_transaction} ->
        Multi.new()
        |> Multi.insert(:idempotency, IdempotencyKey.changeset(instance_id, command_map))
        |> TransactionStoreHelper.build_update(
          :transaction,
          create_transaction,
          attr,
          repo
        )
    end)
  end

  @impl true
  @doc """
  Adds the step to update the event or handle errors after transaction processing.

  This function inspects the results of the previous Multi steps and determines
  whether to mark the event as processed, revert it to pending, schedule a retry,
  or move it to the dead letter queue.

  ## Parameters

    - `multi`: The Ecto.Multi built so far.
    - `event`: The event being processed.
    - `_repo`: The Ecto repository (unused).

  ## Returns

    - The updated `Ecto.Multi` with an `:command_success` or `:command_failure` step.
  """
  def handle_build_transaction(
        multi,
        %{id: eid, command_map: em, instance_id: iid} = event,
        _repo
      ) do
    multi
    |> Multi.merge(fn
      %{transaction: %{id: tid}} ->
        Multi.insert(Multi.new(), :journal_event, fn _ ->
          JournalEvent.build_create(%{
            command_map: em,
            instance_id: iid,
            command_id: eid,
            transaction_id: tid
          })
        end)
        |> Multi.update(:command_success, fn _ ->
          build_mark_as_processed(event)
        end)

      %{
        get_create_transaction_event_error: %{reason: :create_command_not_processed} = exception
      } ->
        Multi.update(Multi.new(), :command_failure, fn _ ->
          build_revert_to_pending(event, exception.message)
        end)

      %{get_create_transaction_event_error: exception} ->
        Multi.update(Multi.new(), :command_failure, fn _ ->
          build_mark_as_dead_letter(event, exception.message)
        end)
    end)
  end
end
