defmodule DoubleEntryLedger.Command.TransferErrorsTest do
  @moduledoc """
  Tests for TransferErrors
  """
  use ExUnit.Case, async: true

  alias DoubleEntryLedger.Command.TransferErrors

  alias DoubleEntryLedger.Command.{
    AccountCommandMap,
    AccountData,
    EntryData,
    TransactionCommandMap,
    TransactionData
  }

  alias DoubleEntryLedger.{Account, Command, Transaction}

  doctest TransferErrors

  describe "from_account_to_command_map_payload/2" do
    test "transfers errors from account changeset to command map" do
      account_changeset = Account.changeset(%Account{}, %{})

      command_map = %AccountCommandMap{payload: %AccountData{}}

      %{changes: %{payload: %{errors: errors}}} =
        TransferErrors.from_account_to_command_map_payload(command_map, account_changeset)

      assert Keyword.equal?(errors,
               currency: {"can't be blank", [validation: :required]},
               address: {"can't be blank", [validation: :required]},
               type: {"invalid account type: ", []},
               type: {"can't be blank", [validation: :required]}
             )
    end

    test "transfers errors for negative_limit and normal_balance" do
      account_changeset =
        Account.changeset(%Account{}, %{
          name: "A",
          type: :asset,
          currency: "USD",
          negative_limit: -1,
          normal_balance: "yy"
        })

      command_map = %AccountCommandMap{
        payload: %AccountData{
          name: "A",
          type: :asset,
          currency: "USD",
          negative_limit: -1,
          normal_balance: "yy"
        }
      }

      %{changes: %{payload: %{errors: errors}}} =
        TransferErrors.from_account_to_command_map_payload(command_map, account_changeset)

      assert Keyword.has_key?(errors, :negative_limit)
      assert Keyword.has_key?(errors, :normal_balance)
    end

    test "does not transfer errors when account changeset is valid" do
      account_changeset =
        Account.changeset(%Account{}, %{
          name: "Valid Name",
          type: :asset,
          currency: "USD",
          address: "account:main"
        })

      command_map = %AccountCommandMap{
        payload: %AccountData{
          name: "Valid Name",
          type: :asset,
          currency: "USD",
          address: "account:main"
        }
      }

      %{changes: %{payload: %{errors: errors}}} =
        TransferErrors.from_account_to_command_map_payload(command_map, account_changeset)

      assert errors == []
    end
  end

  describe "from_command_to_command_map/2" do
    test "transfers errors from command changeset to command map" do
      expected_errors = [
        action: {"invalid in this context", [value: ""]},
        action: {"can't be blank", [validation: :required]},
        instance_address: {"can't be blank", [validation: :required]},
        source: {"can't be blank", [validation: :required]}
      ]

      command_changeset = Command.changeset(%Command{}, %{})

      %{data: %AccountCommandMap{}, errors: errors} =
        TransferErrors.from_command_to_command_map(%AccountCommandMap{}, command_changeset)

      assert Keyword.equal?(errors, expected_errors)

      %{data: %TransactionCommandMap{}, errors: errors} =
        TransferErrors.from_command_to_command_map(%TransactionCommandMap{}, command_changeset)

      assert Keyword.equal?(
               errors,
               Keyword.put(
                 expected_errors,
                 :source_idempk,
                 {"can't be blank", [validation: :required]}
               )
             )
    end

    # Add tests for this function
  end

  describe "from_transaction_to_command_map_payload/2" do
    test "transfers errors from transaction changeset to command map" do
      transaction_changeset =
        Ecto.Changeset.change(%Transaction{}, %{})
        |> Ecto.Changeset.add_error(:status, "some error message")

      command_map = %TransactionCommandMap{payload: %TransactionData{}}

      %{changes: %{payload: %{errors: errors}}} =
        TransferErrors.from_transaction_to_command_map_payload(command_map, transaction_changeset)

      assert Keyword.has_key?(errors, :status)
      assert Keyword.get(errors, :status) == {"some error message", []}
    end

    # `TransactionData` reports its own entry-count errors under the same key.
    test "transfers the entry_count error from transaction changeset to the payload" do
      transaction_changeset =
        Ecto.Changeset.change(%Transaction{}, %{})
        |> Ecto.Changeset.add_error(:entry_count, "cannot change number of entries")

      # A valid payload, so the only entry_count error is the transferred one.
      command_map = %TransactionCommandMap{
        payload: %TransactionData{
          status: :pending,
          entries: [
            %EntryData{account_address: "cash:eur", amount: 100, currency: :EUR},
            %EntryData{account_address: "capital:eur", amount: 100, currency: :EUR}
          ]
        }
      }

      %{changes: %{payload: %{errors: errors}}} =
        TransferErrors.from_transaction_to_command_map_payload(command_map, transaction_changeset)

      assert Keyword.get(errors, :entry_count) == {"cannot change number of entries", []}
    end
  end

  describe "get_all_errors_with_opts/1" do
    test "returns all errors with options" do
      changeset =
        AccountCommandMap.changeset(%AccountCommandMap{}, %{action: :create_account, payload: %{}})

      assert Map.equal?(
               TransferErrors.get_all_errors_with_opts(changeset),
               %{
                 instance_address: [{"can't be blank", [validation: :required]}],
                 source: [{"can't be blank", [validation: :required]}],
                 payload: %{
                   currency: [{"can't be blank", [validation: :required]}],
                   type: [{"can't be blank", [validation: :required]}],
                   address: [{"can't be blank", [validation: :required]}]
                 }
               }
             )
    end
  end
end
