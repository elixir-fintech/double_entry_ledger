defmodule DoubleEntryLedger.Features.StepDefinitions.TelemetryEventsSteps do
  @moduledoc """
  Step definitions for telemetry_events.feature, and the telemetry
  assertions other features share.

  Events are captured by `DoubleEntryLedger.Features.Support.Telemetry`.
  A step names an event by its words after the library prefix: "account
  updated" is `[:double_entry_ledger, :account, :updated]`.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions

  step "a(n) {string} telemetry event is emitted", %{args: [name]} = context do
    event = event_name(name)
    ref = context.telemetry_ref

    assert_received {:telemetry_event, ^ref, ^event, _measurements, _metadata}
    context
  end

  defp event_name(name) do
    [:double_entry_ledger | name |> String.split(" ") |> Enum.map(&String.to_existing_atom/1)]
  end
end
