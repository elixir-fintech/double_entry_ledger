defmodule DoubleEntryLedger.Features.StepDefinitions.AccountUpdatesSteps do
  @moduledoc """
  Step definitions for account_updates.feature.

  Updates go through `AccountStore.update/4`, so through the command
  pipeline; deletion goes through `AccountStore.delete/1`, which writes
  no command or journal event. `When` steps record their result as
  `:update_result` or `:deletion_result` for a later `Then` to judge.

  A quoted value is a `{string}`, an unquoted one an `{atom}`: `{word}`
  would match the quotes too and make the two update steps ambiguous.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import Ecto.Query, only: [from: 2]

  alias DoubleEntryLedger.JournalEvent
  alias DoubleEntryLedger.Repo
  alias DoubleEntryLedger.Stores.AccountStore

  step "I update the account {string} {word} to {string}",
       %{args: [address, field, value]} = context do
    update_account(context, address, %{String.to_existing_atom(field) => value})
  end

  step "I update the account {string} {word} to {atom}",
       %{args: [address, field, value]} = context do
    update_account(context, address, %{String.to_existing_atom(field) => value})
  end

  step "I update the account {string} name to {string} and context to a map",
       %{args: [address, name]} = context do
    update_account(context, address, %{name: name, context: %{"source" => "cucumber"}})
  end

  step "I delete the account {string}", %{args: [address]} = context do
    account = fetch_account!(context, address)

    context
    |> Map.put(:journal_events_before_deletion, count_journal_events(context))
    |> Map.put(:deletion_result, AccountStore.delete(account.id))
  end

  step "the account update succeeds", context do
    assert {:ok, _account} = context.update_result
    context
  end

  # A missing account is reported as a top-level changeset error, not
  # under `:payload`, so the step matches the message rather than a field.
  step "the account update fails with {string}", %{args: [message]} = context do
    assert {:error, %Ecto.Changeset{} = changeset} = context.update_result
    errors = Ecto.Changeset.traverse_errors(changeset, fn {msg, _opts} -> msg end)

    assert message in (errors |> Map.values() |> List.flatten()),
           "expected #{inspect(message)}, got: #{inspect(errors)}"

    context
  end

  step "the account deletion is rejected for {string}", %{args: [field]} = context do
    assert {:error, %Ecto.Changeset{} = changeset} = context.deletion_result
    errors = Ecto.Changeset.traverse_errors(changeset, fn {msg, _opts} -> msg end)

    assert Map.has_key?(errors, String.to_existing_atom(field)),
           "expected a #{field} error, got: #{inspect(errors)}"

    context
  end

  step "the account {string} has {word} {string}",
       %{args: [address, field, expected]} = context do
    assert Map.fetch!(fetch_account!(context, address), String.to_existing_atom(field)) ==
             expected

    context
  end

  step "the account {string} has {word} {atom}",
       %{args: [address, field, expected]} = context do
    assert Map.fetch!(fetch_account!(context, address), String.to_existing_atom(field)) ==
             expected

    context
  end

  step "the account {string} exists", %{args: [address]} = context do
    fetch_account!(context, address)
    context
  end

  step "the account {string} still exists", %{args: [address]} = context do
    fetch_account!(context, address)
    context
  end

  step "no account {string} exists", %{args: [address]} = context do
    assert AccountStore.get_by_address(context.instance.address, address) == nil
    context
  end

  step "the account {string} no longer exists", %{args: [address]} = context do
    assert {:ok, _account} = context.deletion_result
    assert AccountStore.get_by_address(context.instance.address, address) == nil
    context
  end

  step "no journal event is written for the deletion", context do
    assert count_journal_events(context) == context.journal_events_before_deletion
    context
  end

  defp update_account(context, address, attrs) do
    result = AccountStore.update(context.instance.address, address, attrs)
    Map.put(context, :update_result, result)
  end

  defp fetch_account!(context, address) do
    account = AccountStore.get_by_address(context.instance.address, address)
    assert account != nil, "no account named #{inspect(address)}"
    account
  end

  defp count_journal_events(context) do
    Repo.aggregate(
      from(j in JournalEvent, where: j.instance_id == ^context.instance.id),
      :count
    )
  end
end
