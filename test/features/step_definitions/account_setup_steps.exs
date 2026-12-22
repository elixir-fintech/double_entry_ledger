defmodule DoubleEntryLedger.Features.StepDefinitions.AccountSetupSteps do
  @moduledoc """
  Step definitions for account_setup.feature, and the account-creation
  steps every other feature builds on.

  Accounts are created through `AccountStore.create/3`, so each one goes
  through the command pipeline. `Given` steps must succeed; `When` steps
  record their result as `:account_result` for a later `Then` to judge.

  Type and normal balance are `{atom}` parameters: unlike `{word}`, an
  `{atom}` never matches a quoted value, so `a "miscellaneous" account`
  reaches the `{string}` step instead of being ambiguous with it.
  Currencies are passed as strings and cast by the account's
  `Ecto.Enum`, so an unknown code like XYZ is rejected by validation
  rather than by the step itself.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias DoubleEntryLedger.Stores.AccountStore

  step "a(n) {atom} account {string} in {word}",
       %{args: [type, address, currency]} = context do
    create_account!(context, %{address: address, type: type, currency: currency})
  end

  step "a(n) {atom} account {string} in {word} with negative limit {int}",
       %{args: [type, address, currency, limit]} = context do
    create_account!(context, %{
      address: address,
      type: type,
      currency: currency,
      negative_limit: limit
    })
  end

  step "I create a(n) {atom} account {string} in {word}",
       %{args: [type, address, currency]} = context do
    create_account(context, %{address: address, type: type, currency: currency})
  end

  step "I create a {string} account {string} in {word}",
       %{args: [type, address, currency]} = context do
    create_account(context, %{address: address, type: type, currency: currency})
  end

  step "I create a(n) {atom} account {string} in {word} with negative limit {int}",
       %{args: [type, address, currency, limit]} = context do
    create_account(context, %{
      address: address,
      type: type,
      currency: currency,
      negative_limit: limit
    })
  end

  step "I create a(n) {atom} account {string} in {word} with normal balance {atom}",
       %{args: [type, address, currency, normal_balance]} = context do
    create_account(context, %{
      address: address,
      type: type,
      currency: currency,
      normal_balance: normal_balance
    })
  end

  step "I create a(n) {atom} account without a currency",
       %{args: [type]} = context do
    create_account(context, %{address: "no:currency", type: type})
  end

  # Every rejection, whether caught by command-map validation or by the
  # account changeset in the worker, comes back as an AccountCommandMap
  # changeset with the offending field's errors nested under `:payload`.
  step "the account creation is rejected for {string}",
       %{args: [field]} = context do
    assert {:error, %Ecto.Changeset{} = changeset} = context.account_result

    assert %{payload: payload_errors} =
             Ecto.Changeset.traverse_errors(changeset, fn {message, _opts} -> message end)

    assert Map.has_key?(payload_errors, String.to_existing_atom(field)),
           "expected a #{field} error, got: #{inspect(payload_errors)}"

    context
  end

  step "the account {string} has normal balance {atom}",
       %{args: [address, expected]} = context do
    assert fetch_account!(context, address).normal_balance == expected
    context
  end

  step "the account {string} has negative limit {int}",
       %{args: [address, expected]} = context do
    assert fetch_account!(context, address).negative_limit == expected
    context
  end

  defp create_account!(context, attrs) do
    assert {:ok, _account} = AccountStore.create(context.instance.address, attrs)
    context
  end

  defp create_account(context, attrs) do
    Map.put(context, :account_result, AccountStore.create(context.instance.address, attrs))
  end

  defp fetch_account!(context, address) do
    account = AccountStore.get_by_address(context.instance.address, address)
    assert account != nil, "no account named #{inspect(address)}"
    account
  end
end
