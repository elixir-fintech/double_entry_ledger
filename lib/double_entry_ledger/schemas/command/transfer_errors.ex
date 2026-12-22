defmodule DoubleEntryLedger.Command.TransferErrors do
  @moduledoc """
  Provides functions to extract and manipulate error information from Ecto changesets.

  This module handles the propagation of validation errors between different schema types
  in the double entry ledger system. It ensures that when validation fails at any level
  (accounts, transactions, commands), the errors are properly mapped back to the appropriate
  command map structure for consistent error handling and reporting.

  The main functionality includes:
  - Transferring errors from account changesets to command maps
  - Transferring errors from command changesets to command maps
  - Transferring errors from transaction changesets to command maps
  - Extracting and formatting error messages from changesets
  """

  alias Ecto.Changeset

  alias DoubleEntryLedger.Command.{
    AccountCommandMap,
    AccountData,
    EntryData,
    IdempotencyKey,
    TransactionCommandMap,
    TransactionData
  }

  alias DoubleEntryLedger.{Account, Command, Transaction}

  @typedoc """
  Union type representing either an AccountCommandMap or TransactionCommandMap.

  These are the two main command map types that can contain validation errors
  that need to be transferred and properly attributed.
  """
  @type command_map :: AccountCommandMap.t() | TransactionCommandMap.t()

  @typedoc """
  Union type representing either AccountData or TransactionData.
  """
  @type payload :: AccountData.t() | TransactionData.t()

  @typedoc """
  Union of command-related types used for parameterizing changeset specs when
  transferring errors. This can be a command map or its payload type.
  """
  @type command_related :: command_map | payload

  @doc """
  Transfers validation errors from an account changeset to a command map changeset.

  When account validation fails during command processing, this function ensures
  those errors are properly reflected in the command map structure, maintaining
  full error context and attribution.

  ## Parameters

    - `command_map`: The command map that contains the account data
    - `account_changeset`: Account changeset containing validation errors

  ## Returns

    - `Ecto.Changeset.t()`: Command map changeset with propagated account errors
  """
  @spec from_account_to_command_map_payload(AccountCommandMap.t(), Ecto.Changeset.t(Account.t())) ::
          Ecto.Changeset.t(AccountCommandMap.t())
  def from_account_to_command_map_payload(command_map, account_changeset) do
    cs =
      build_command_map_changeset(command_map)
      |> Changeset.put_embed(
        :payload,
        build_payload_changeset(command_map, account_changeset)
      )
      |> Map.put(:action, :insert)

    cs
  end

  @doc """
  Maps command validation errors to a command map changeset.

  When a command fails validation during creation or update, this function ensures
  those errors are properly reflected in the command map structure, maintaining full
  error context and attribution.

  ## Parameters

    - `command_map`: The original command map
    - `command_changeset`: Command changeset containing validation errors

  ## Returns

    - `Ecto.Changeset.t()`: Command map changeset with propagated errors
  """
  @spec from_command_to_command_map(em, Changeset.t(Command.t())) ::
          Changeset.t(em)
        when em: command_map
  def from_command_to_command_map(command_map, command_changeset) do
    build_command_map_changeset(command_map)
    |> transfer_errors_between_changesets(command_changeset, [:update_idempk, :source_idempk])
    |> Map.put(:action, :insert)
  end

  @doc """
  Transfers transaction validation errors to a command map payload changeset.

  The returned command map changeset embeds a payload changeset that includes the propagated
  transaction errors (e.g., status and entry-level errors).
  """
  @spec from_transaction_to_command_map_payload(
          TransactionCommandMap.t(),
          Ecto.Changeset.t(Transaction.t())
        ) ::
          Ecto.Changeset.t(TransactionCommandMap.t())
  def from_transaction_to_command_map_payload(command_map, trx_changeset) do
    build_command_map_changeset(command_map)
    |> Changeset.put_embed(
      :payload,
      build_payload_changeset(command_map, trx_changeset)
    )
    |> Map.put(:action, :insert)
  end

  @spec from_idempotency_key_to_command_map(
          TransactionCommandMap.t(),
          Ecto.Changeset.t(IdempotencyKey.t())
        ) ::
          Ecto.Changeset.t(TransactionCommandMap.t())
  def from_idempotency_key_to_command_map(command_map, ik_changeset) do
    build_command_map_changeset(command_map)
    |> transfer_errors_between_changesets(ik_changeset, [:key_hash])
  end

  @doc """
  Returns errors grouped by field as a map of lists of `{message_template, opts}` tuples.

  Messages are not interpolated; templates and their options are preserved for
  downstream formatting, translation, or logging.
  """
  def get_all_errors_with_opts(changeset) do
    Changeset.traverse_errors(changeset, fn {msg, opts} ->
      {msg, opts}
    end)
  end

  defp add_unique_errors_to_changeset(changeset, field, errors) do
    case Map.get(errors, field) do
      nil ->
        changeset

      field_errors when is_list(field_errors) ->
        add_unique_field_errors(changeset, field, field_errors)
    end
  end

  defp add_unique_field_errors(changeset, field, field_errors) do
    field_errors
    |> Enum.uniq_by(fn {msg, opts} -> {msg, Enum.sort(opts)} end)
    |> Enum.reduce(changeset, fn {msg, opts}, cs ->
      if has_error?(cs, field, msg, opts) do
        cs
      else
        Changeset.add_error(cs, field, msg, opts)
      end
    end)
  end

  def has_error?(%Changeset{errors: errors}, field, msg, opts) do
    norm_opts = Enum.sort(opts)

    Enum.any?(errors, fn
      {^field, {^msg, error_opts}} -> Enum.sort(error_opts) == norm_opts
      _ -> false
    end)
  end

  @doc false
  @spec transfer_errors_between_changesets(
          Changeset.t(er),
          Changeset.t(),
          list(atom())
        ) ::
          Changeset.t(er)
        when er: command_related
  defp transfer_errors_between_changesets(changeset, entity_changeset, keys) do
    errors = get_all_errors_with_opts(entity_changeset)

    keys
    |> Enum.reduce(changeset, &add_unique_errors_to_changeset(&2, &1, errors))
  end

  @doc false
  @spec build_command_map_changeset(em) :: Changeset.t(em) when em: command_map
  defp build_command_map_changeset(%AccountCommandMap{} = command_map) do
    %AccountCommandMap{}
    |> AccountCommandMap.changeset(AccountCommandMap.to_map(command_map))
  end

  @doc false
  defp build_command_map_changeset(%TransactionCommandMap{} = command_map) do
    %TransactionCommandMap{}
    |> TransactionCommandMap.changeset(TransactionCommandMap.to_map(command_map))
    |> Map.put(:action, "insert")
  end

  @doc false
  @spec build_payload_changeset(AccountCommandMap.t(), Changeset.t()) ::
          Changeset.t(AccountData.t())
  @spec build_payload_changeset(TransactionCommandMap.t(), Changeset.t()) ::
          Changeset.t(TransactionData.t())
  defp build_payload_changeset(%{payload: %AccountData{} = payload}, account_changeset) do
    %AccountData{}
    |> AccountData.changeset(AccountData.to_map(payload))
    |> transfer_errors_between_changesets(account_changeset, [
      :address,
      :name,
      :type,
      :currency,
      :negative_limit,
      :description,
      :normal_balance,
      :context
    ])
    |> Map.put(:action, :insert)
  end

  @doc false
  defp build_payload_changeset(%{payload: %TransactionData{} = payload}, transaction_changeset) do
    %TransactionData{}
    |> TransactionData.changeset(TransactionData.to_map(payload))
    |> transfer_errors_between_changesets(transaction_changeset, [:status, :entry_count])
    |> Changeset.put_embed(
      :entries,
      get_entry_changesets_with_errors(payload, transaction_changeset)
    )
    |> Map.put(:action, :insert)
  end

  @doc false
  @spec add_entry_data_errors(Changeset.t(EntryData.t()), map()) :: Changeset.t(EntryData.t())
  defp add_entry_data_errors(changeset, entry_errors) do
    [:currency, :amount, :account_id]
    |> Enum.reduce(changeset, &add_unique_errors_to_changeset(&2, &1, entry_errors))
  end

  @doc false
  @spec get_entry_changesets_with_errors(TransactionData.t(), map()) :: [
          Changeset.t(EntryData.t())
        ]
  defp get_entry_changesets_with_errors(%{entries: entries}, trx_changeset) do
    entry_errors = get_entry_errors(trx_changeset)

    entries
    |> Enum.with_index()
    |> Enum.map(&build_entry_data_changeset(&1, entry_errors))
  end

  @doc false
  @spec build_entry_data_changeset({EntryData.t(), integer()}, list()) ::
          Changeset.t(EntryData.t())
  defp build_entry_data_changeset({entry_data, index}, entry_errors) do
    # A transaction changeset can carry fewer entries than the payload (an
    # archived create has none), so missing indexes mean "no errors".
    errors = Enum.at(entry_errors, index, %{})

    %EntryData{}
    |> EntryData.changeset(EntryData.to_map(entry_data))
    |> add_entry_data_errors(errors)
    |> add_sign_error(errors)
    |> add_available_error(errors)
    |> Map.put(:action, :insert)
  end

  @spec add_sign_error(Changeset.t(EntryData.t()), map()) :: Changeset.t(EntryData.t())
  defp add_sign_error(changeset, errors) do
    case Map.get(errors, :type) do
      nil ->
        changeset

      [{msg, opts} | _] = list when is_list(list) ->
        Changeset.add_error(changeset, :amount, msg, opts)

      {msg, opts} ->
        Changeset.add_error(changeset, :amount, msg, opts)
    end
  end

  # Balance-limit errors land on the entry's account (`account.available`);
  # the entry's amount is what caused them, so surface them there.
  @spec add_available_error(Changeset.t(EntryData.t()), map()) :: Changeset.t(EntryData.t())
  defp add_available_error(changeset, %{account: %{available: available_errors}}) do
    add_unique_field_errors(changeset, :amount, available_errors)
  end

  defp add_available_error(changeset, _errors), do: changeset

  @doc false
  @spec get_entry_errors(Changeset.t(TransactionCommandMap.t())) :: [map()]
  defp get_entry_errors(trx_changeset) do
    get_all_errors_with_opts(trx_changeset)
    |> Map.get(:entries, [])
  end
end
