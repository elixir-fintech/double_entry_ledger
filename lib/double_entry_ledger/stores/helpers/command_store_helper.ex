defmodule DoubleEntryLedger.Stores.CommandStoreHelper do
  @moduledoc """
  Helper functions for command processing in the Double Entry Ledger system.

  This module provides reusable utilities for working with commands, focusing on common
  operations like building changesets, retrieving related commands and transactions, and
  creating multi operations for use in Ecto transactions.

  ## Key Functionality

  * **Changeset Building**: Create Command changesets from TransactionCommandMaps or AccountCommandMaps
  * **Command Relationships**: Look up related commands by source identifiers
  * **Transaction Linking**: Find transactions and accounts associated with commands
  * **Ecto.Multi Integration**: Build multi operations for atomic database transactions

  ## Usage Examples

  Building a changeset from a CommandMap:

      event_changeset = CommandStoreHelper.build_create(command_map, instance_id)

  Adding a step to get a create command's transaction:

      multi =
        Ecto.Multi.new()
        |> CommandStoreHelper.build_get_create_transaction_command_transaction(:transaction, update_command)

  ## Implementation Notes

  This module is primarily used internally by CommandStore and CommandWorker modules to
  share common functionality and reduce code duplication.
  """
  import Ecto.Query, only: [from: 2]

  alias DoubleEntryLedger.{
    Account,
    Command,
    Entry,
    JournalEvent,
    PendingTransactionLookup,
    Transaction
  }

  alias DoubleEntryLedger.Command.{AccountCommandMap, TransactionCommandMap}
  alias DoubleEntryLedger.Repo.Proxy, as: Repo
  alias DoubleEntryLedger.Workers.CommandWorker.UpdateCommandError
  alias Ecto.Changeset
  alias Ecto.Multi

  @doc """
  Builds an Command changeset from a TransactionCommandMap or AccountCommandMap.

  Creates a new Command changeset suitable for database insertion, converting the
  provided command map structure into the appropriate Command attributes.

  ## Parameters

  * `command_map` - Either a TransactionCommandMap or AccountCommandMap struct containing command data

  ## Returns

  * `Ecto.Changeset.t(Command.t())` - A changeset for creating a new Command

  """
  @spec build_create(TransactionCommandMap.t() | AccountCommandMap.t(), Ecto.UUID.t()) ::
          Changeset.t(Command.t())
  def build_create(%TransactionCommandMap{} = command_map, instance_id) do
    %Command{}
    |> Command.changeset(%{
      instance_id: instance_id,
      command_map: TransactionCommandMap.to_map(command_map),
      trace_context: command_map.trace_context
    })
  end

  def build_create(%AccountCommandMap{} = command_map, instance_id) do
    %Command{}
    |> Command.changeset(%{
      instance_id: instance_id,
      command_map: AccountCommandMap.to_map(command_map),
      trace_context: command_map.trace_context
    })
  end

  @doc """
  Retrieves a command by its action and source identifiers with preloaded associations.

  This function looks up a command using its action,
      command_map
      |> TransactionCommandMap.to_map()
      |> Map.put(:instance_id, instance_id)
      |> Mts action, source system identifier,
  source-specific identifier, and instance ID. The returned command includes preloaded
  associations for command_queue_item, account, and transaction with its entries.

  ## Parameters

    - `action`: The command action atom (e.g., `:create_transaction`, `:create_account`)
    - `source`: The source system identifier (e.g., "accounting_system", "api")
    - `source_idempk`: The source-specific identifier (e.g., "invoice_123", "tx_456")
    - `instance_id`: The instance UUID that groups related events

  ## Returns

    - `Command.t() | nil`: The found command with preloaded associations, or nil if not found

  ## Preloaded Associations

  The returned command includes:
  - `:command_queue_item` - Processing status and retry information
  - `:account` - Associated account (for account-related events)
  - `transaction: [entries: :account]` - Transaction with its entries and accounts

  """
  @spec get_command_by(atom(), String.t(), String.t(), Ecto.UUID.t()) ::
          Command.t() | nil
  def get_command_by(action, source, source_idempk, instance_id) do
    from(e in Command,
      where:
        e.instance_id == ^instance_id and
          fragment("command_map->>? = ?", "action", ^Atom.to_string(action)) and
          fragment("command_map->>? = ?", "source", ^source) and
          fragment("command_map->>? = ?", "source_idempk", ^source_idempk),
      limit: 1,
      preload: [:command_queue_item, transaction: [entries: :account]]
    )
    |> Repo.one()
  end

  @doc """
  Gets the transaction associated with a create-transaction command.

  This function finds the original create transaction command corresponding to an update command
  and returns its associated transaction. Used primarily when processing update events
  to locate the original transaction to modify.

  A pending transaction is found through its `PendingTransactionLookup` row. That row is deleted
  when the transaction is posted or archived, and a transaction created as posted never has one,
  so when there is no row the create's journal event is searched for a posted or archived
  transaction. Such a transaction is returned as well: updating it fails with the status error of
  `Transaction.finalized_changeset/2`. A lookup row never runs the second query.

  ## Parameters

  * `update_command` - A Command struct containing source, source_idempk, and instance_id

  ## Returns

  * `{:ok, {Transaction.t(), Command.t()}}` - The transaction and create command if found and processed
  * Raises `UpdateCommandError` if the create command doesn't exist or isn't processed

  """
  @spec get_create_transaction_command_transaction(Command.t()) ::
          {:ok, {Transaction.t(), Command.t()}}
          | {:error | :pending_error, String.t(), Command.t() | nil}
  def get_create_transaction_command_transaction(command) do
    case pending_transaction_lookup(command) do
      %{transaction: transaction, command: create_command} when not is_nil(transaction) ->
        {:ok, {transaction, create_command}}

      %{command: create_command} when not is_nil(create_command) ->
        raise UpdateCommandError,
          create_command: create_command,
          update_command: command

      nil ->
        finalized_transaction_or_raise(command)

      _ ->
        raise UpdateCommandError,
          create_command: nil,
          update_command: command
    end
  end

  @spec finalized_transaction_or_raise(Command.t()) :: {:ok, {Transaction.t(), Command.t() | nil}}
  defp finalized_transaction_or_raise(command) do
    case finalized_transaction_journal_event(command) do
      %{transaction: transaction, command: create_command} ->
        {:ok, {transaction, create_command}}

      nil ->
        raise UpdateCommandError,
          create_command: nil,
          update_command: command
    end
  end

  @doc """
  Builds an Ecto.Multi step to get a create-transaction command's transaction.

  This function adds a step to an Ecto.Multi that retrieves the transaction associated with
  the create command corresponding to an update command. Handles error cases by wrapping
  exceptions in the result tuple.

  ## Parameters

  * `multi` - The Ecto.Multi instance to add the step to
  * `step` - The atom representing the step name in the Multi
  * `command_or_step` - Either a Command struct or the name of a previous step in the Multi

  ## Returns

  * `Ecto.Multi.t()` - The updated Multi instance with the new step added

  """
  @spec build_get_create_transaction_command_transaction(
          Ecto.Multi.t(),
          atom(),
          Command.t() | atom()
        ) ::
          Ecto.Multi.t()
  def build_get_create_transaction_command_transaction(multi, step, command_or_step) do
    multi
    |> Multi.run(step, fn _, changes ->
      command = get_command(command_or_step, changes)

      try do
        {:ok, {transaction, _}} = get_create_transaction_command_transaction(command)
        {:ok, transaction}
      rescue
        e in UpdateCommandError ->
          {:ok, {:error, e}}
      end
    end)
  end

  @spec pending_transaction_lookup(Command.t()) :: PendingTransactionLookup.t() | nil
  defp pending_transaction_lookup(%{
         instance_id: iid,
         command_map: %{source: s, source_idempk: sidpk}
       }) do
    from(ptl in PendingTransactionLookup,
      where: ptl.instance_id == ^iid and ptl.source == ^s and ptl.source_idempk == ^sidpk,
      limit: 1,
      preload: [command: :command_queue_item, transaction: [entries: :account]]
    )
    |> Repo.one()
  end

  # The create's journal event with its transaction, when that transaction is
  # posted or archived. The filter matches the expression index
  # `idx_journal_events_create_transaction_triple_expr`.
  @spec finalized_transaction_journal_event(Command.t()) :: JournalEvent.t() | nil
  defp finalized_transaction_journal_event(%{
         instance_id: iid,
         command_map: %{source: s, source_idempk: sidpk}
       }) do
    from(je in JournalEvent,
      join: t in assoc(je, :transaction),
      left_join: c in assoc(je, :command),
      where:
        je.instance_id == ^iid and
          fragment("(?->>'action') = 'create_transaction'", je.command_map) and
          fragment("(?->>'source') = ?", je.command_map, ^s) and
          fragment("(?->>'source_idempk') = ?", je.command_map, ^sidpk) and
          t.status in [:posted, :archived],
      limit: 1,
      preload: [transaction: t, command: c]
    )
    |> Repo.one()
  end

  @spec base_transaction_query(Ecto.UUID.t()) :: Ecto.Query.t()
  def base_transaction_query(transaction_id) do
    from(c in Command,
      join: t in assoc(c, :transaction),
      where: t.id == ^transaction_id,
      preload: [:command_queue_item, transaction: :entries]
    )
  end

  @spec base_account_query(Ecto.UUID.t()) :: Ecto.Query.t()
  def base_account_query(account_id) do
    from(c in Command,
      join: a in assoc(c, :account),
      where: a.id == ^account_id,
      select: c
    )
  end

  @spec transaction_events_for_account_query(Ecto.UUID.t()) :: Ecto.Query.t()
  def transaction_events_for_account_query(account_id) do
    from(c in Command,
      join: t in assoc(c, :transaction),
      join: ety in Entry,
      on: ety.transaction_id == t.id,
      join: a in Account,
      on: a.id == ety.account_id,
      where: a.id == ^account_id,
      select: c
    )
  end

  @spec get_command(Command.t() | atom(), map()) :: Command.t()
  defp get_command(command_or_step, changes) do
    cond do
      is_struct(command_or_step, Command) -> command_or_step
      is_atom(command_or_step) -> Map.fetch!(changes, command_or_step)
    end
  end
end
