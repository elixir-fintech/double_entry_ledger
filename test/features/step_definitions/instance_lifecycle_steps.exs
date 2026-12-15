defmodule DoubleEntryLedger.Features.StepDefinitions.InstanceLifecycleSteps do
  @moduledoc """
  Step definitions for instance_lifecycle.feature: creating, describing,
  configuring, updating and deleting ledger instances through
  `InstanceStore`, and validating an instance's books with
  `Instance.validate_account_balances/1`. The plain and addressed
  `a ledger instance` steps live in `TransactionPostingSteps`.

  `Given` steps must succeed and set `:instance`. `When` steps that may
  be refused record their result for a later `Then`: a creation as
  `:instance_creation`, a deletion as `:instance_deletion`.

  "Its description" is the description of the instance the scenario
  last created, updated or confirmed to exist, kept by address as
  `:subject_address`. Every assertion re-reads the instance from the
  database instead of trusting a struct returned earlier.

  Unbalanced books cannot be produced through the ledger, so the
  overwrite steps write an account's balance with `Repo.update_all/2`,
  bypassing the account changeset.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import Ecto.Query, only: [from: 2]

  alias DoubleEntryLedger.{Account, Instance, Repo}
  alias DoubleEntryLedger.Stores.{AccountStore, InstanceStore}

  step "no ledger instance exists", context do
    assert {:ok, {[], _meta}} = InstanceStore.list()
    context
  end

  step "a ledger instance {string} described as {string}",
       %{args: [address, description]} = context do
    create_instance!(context, %{address: address, description: description})
  end

  step "a ledger instance {string} with config:", %{args: [address]} = context do
    create_instance!(context, %{address: address, config: config_table(context)})
  end

  step "I create a ledger instance {string} described as {string}",
       %{args: [address, description]} = context do
    create_instance(context, %{address: address, description: description})
  end

  step "I create a ledger instance {string}", %{args: [address]} = context do
    create_instance(context, %{address: address})
  end

  step "I create a ledger instance without an address", context do
    create_instance(context, %{description: "no address"})
  end

  step "I create a ledger instance {string} with config:", %{args: [address]} = context do
    create_instance(context, %{address: address, config: config_table(context)})
  end

  step "I update the instance {string} description to {string}",
       %{args: [address, description]} = context do
    instance = instance!(address)
    assert {:ok, _updated} = InstanceStore.update(instance.id, %{description: description})

    Map.put(context, :subject_address, address)
  end

  # The config map is replaced as a whole on update, so the step merges
  # the one key into the stored config before writing it back.
  step "I update the instance {string} config {string} to {string}",
       %{args: [address, key, value]} = context do
    instance = instance!(address)
    config = Map.put(instance.config, key, value)
    assert {:ok, _updated} = InstanceStore.update(instance.id, %{config: config})

    Map.put(context, :subject_address, address)
  end

  step "I delete the instance {string}", %{args: [address]} = context do
    Map.put(context, :instance_deletion, InstanceStore.delete(instance!(address).id))
  end

  step "the instance {string} exists", %{args: [address]} = context do
    instance!(address)
    Map.put(context, :subject_address, address)
  end

  step "the instance {string} still exists", %{args: [address]} = context do
    instance!(address)
    context
  end

  step "the instance {string} no longer exists", %{args: [address]} = context do
    assert {:ok, %Instance{address: ^address}} = context.instance_deletion
    assert InstanceStore.get_by_address(address) == nil
    context
  end

  step "its description is {string}", %{args: [description]} = context do
    assert instance!(context.subject_address).description == description
    context
  end

  step "the instance {string} has config {string} set to {string}",
       %{args: [address, key, value]} = context do
    assert Map.fetch(instance!(address).config, key) == {:ok, value}
    context
  end

  # Every refused creation fails on its address alone.
  step "the instance creation is rejected with {string}", %{args: [message]} = context do
    assert {:error, %Ecto.Changeset{errors: [address: {^message, _}]}} =
             context.instance_creation

    context
  end

  # Every scenario that refuses a deletion has commands in the
  # instance's history, and the commands foreign key is the first one
  # Postgres checks. `Instance.delete_changeset/1` maps it with
  # `foreign_key_constraint/3`, whose default message this is.
  step "the instance deletion is rejected", context do
    assert {:error, %Ecto.Changeset{errors: errors}} = context.instance_deletion

    assert errors == [
             commands:
               {"does not exist",
                [constraint: :foreign, constraint_name: "commands_instance_id_fkey"]}
           ]

    context
  end

  step "I validate the balances of the ledger instance", context do
    instance = InstanceStore.get_by_id(context.instance.id)
    Map.put(context, :validation_result, Instance.validate_account_balances(instance))
  end

  step "validation succeeds", context do
    assert {:ok, _report} = context.validation_result
    context
  end

  step "validation fails", context do
    assert {:error, _report} = context.validation_result
    context
  end

  step "the {atom} debit of {string} is overwritten in the database with {int}",
       %{args: [kind, address, debit]} = context do
    account = AccountStore.get_by_address(context.instance.address, address)
    assert %Account{} = account, "no account named #{inspect(address)}"

    balance = %{Map.fetch!(account, kind) | debit: debit}
    query = from(a in Account, where: a.id == ^account.id)
    assert {1, nil} = Repo.update_all(query, set: [{kind, balance}])

    context
  end

  step "the {word} validation report shows posted debit {int} and posted credit {int}",
       %{args: [currency, debit, credit]} = context do
    assert %{posted_debit: ^debit, posted_credit: ^credit} =
             report_for(context, currency)

    context
  end

  step "the {word} validation report shows pending debit {int} and pending credit {int}",
       %{args: [currency, debit, credit]} = context do
    assert %{pending_debit: ^debit, pending_credit: ^credit} =
             report_for(context, currency)

    context
  end

  defp create_instance!(context, attrs) do
    assert {:ok, instance} = InstanceStore.create(attrs)
    Map.put(context, :instance, instance)
  end

  defp create_instance(context, attrs) do
    context
    |> Map.put(:instance_creation, InstanceStore.create(attrs))
    |> Map.put(:subject_address, attrs[:address])
  end

  defp config_table(context) do
    Map.new(context.datatable.maps, &{&1["key"], &1["value"]})
  end

  defp report_for(context, currency) do
    {_result, report} = context.validation_result
    Map.fetch!(report, String.to_existing_atom(currency))
  end

  defp instance!(address) do
    instance = InstanceStore.get_by_address(address)
    assert %Instance{} = instance, "no ledger instance #{inspect(address)}"
    instance
  end
end
