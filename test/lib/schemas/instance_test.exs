defmodule DoubleEntryLedger.InstanceTest do
  @moduledoc """
  This module contains tests for the instance
  """
  use DoubleEntryLedger.RepoCase

  alias DoubleEntryLedger.Command.IdempotencyKey
  alias DoubleEntryLedger.{Instance, Repo}

  import DoubleEntryLedger.AccountFixtures
  import DoubleEntryLedger.InstanceFixtures
  import DoubleEntryLedger.TransactionFixtures

  doctest Instance

  describe "changeset/2" do
    test "Address is only required field" do
      assert %Ecto.Changeset{
               valid?: false,
               errors: [
                 address: {"can't be blank", [validation: :required]}
               ]
             } = Instance.changeset(%Instance{}, %{})
    end

    test "rejects an address ending in a newline" do
      assert %Ecto.Changeset{
               valid?: false,
               errors: [
                 address: {"is not a valid address", [validation: :format]}
               ]
             } = Instance.changeset(%Instance{}, %{address: "some:address\n"})
    end

    test "it enforces unique address" do
      instance_fixture(%{address: "some:address"})

      assert {:error, changeset} =
               Repo.insert(Instance.changeset(%Instance{}, %{address: "some:address"}))

      assert %Ecto.Changeset{
               valid?: false,
               errors: [
                 address:
                   {"has already been taken",
                    [constraint: :unique, constraint_name: "unique_address"]}
               ]
             } = changeset
    end

    test "sets the config and metadata to empty maps at insert" do
      {:ok, instance} =
        Repo.insert(
          Instance.changeset(%Instance{}, %{address: "some:name"}),
          returning: true
        )

      assert %Instance{
               config: %{}
             } = instance
    end
  end

  describe "delete_changeset/1" do
    setup [:create_instance]

    test "it works for an instance with no accounts or transactions", %{instance: inst} do
      assert %Ecto.Changeset{
               valid?: true,
               changes: %{}
             } = Instance.delete_changeset(inst)
    end

    test "it can't be deleted for instance with accounts", %{instance: inst} do
      account_fixture(instance_id: inst.id)
      assert {:error, changeset} = Repo.delete(Instance.delete_changeset(inst))

      assert %Ecto.Changeset{
               valid?: false,
               errors: [
                 accounts:
                   {"are still associated with this entry",
                    [constraint: :no_assoc, constraint_name: _]}
               ]
             } = changeset
    end

    # An idempotency key is the one record besides an account or a
    # transaction that can exist without a command, whose foreign key
    # Postgres would otherwise report first.
    test "it can't be deleted for instance with only an idempotency key", %{instance: inst} do
      key_map = %{action: :create_transaction, source: "s", source_idempk: "k"}
      Repo.insert!(IdempotencyKey.changeset(inst.id, key_map))

      assert {:error, changeset} = Repo.delete(Instance.delete_changeset(inst))

      assert %Ecto.Changeset{
               valid?: false,
               errors: [
                 idempotency_keys:
                   {"are still associated with this entry",
                    [constraint: :foreign, constraint_name: "idempotency_keys_instance_id_fkey"]}
               ]
             } = changeset
    end

    # Postgres reports only the first foreign key a delete violates, so
    # every one that can refuse the delete must map to a changeset error.
    test "it maps every foreign key that can refuse the delete", %{instance: inst} do
      %{rows: rows} =
        Repo.query!(
          "SELECT conname FROM pg_constraint WHERE contype = 'f' AND confdeltype <> 'c' AND confrelid = $1::text::regclass ORDER BY conname",
          ["#{Instance.__schema__(:prefix)}.instances"]
        )

      blocking = List.flatten(rows)
      mapped = Enum.map(Instance.delete_changeset(inst).constraints, & &1.constraint)

      assert blocking -- mapped == []
    end
  end

  describe "validate_account_balances" do
    setup [:create_instance, :create_accounts]

    test "it works for empty accounts", %{instance: inst} do
      assert {
               :ok,
               %{EUR: %{pending_credit: 0, pending_debit: 0, posted_credit: 0, posted_debit: 0}}
             } = Instance.validate_account_balances(inst)
    end

    test "it works for balanced accounts", %{instance: inst} = ctx do
      create_transaction(ctx)
      create_transaction(ctx, :posted)

      assert {
               :ok,
               %{
                 EUR: %{
                   pending_credit: 100,
                   pending_debit: 100,
                   posted_credit: 100,
                   posted_debit: 100
                 }
               }
             } = Instance.validate_account_balances(inst)
    end

    test "it fails when debits and credits balance only across currencies", %{instance: inst} do
      account_fixture(
        instance_id: inst.id,
        currency: :EUR,
        type: :asset,
        normal_balance: :debit,
        posted: %{amount: 100, debit: 100, credit: 0}
      )

      account_fixture(
        instance_id: inst.id,
        currency: :USD,
        type: :liability,
        normal_balance: :credit,
        posted: %{amount: 100, debit: 0, credit: 100}
      )

      assert {:error, _} = Instance.validate_account_balances(inst)
    end
  end
end
