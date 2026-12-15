defmodule DoubleEntryLedger.Features.StepDefinitions.TelemetryEventsSteps do
  @moduledoc """
  Step definitions for telemetry_events.feature, and the telemetry
  assertions other features share.

  Events are captured by `DoubleEntryLedger.Features.Support.Telemetry`.
  A step names an event by its words after the library prefix, an
  underscore in a segment read as a space: "account updated" is
  `[:double_entry_ledger, :account, :updated]` and "command dead letter"
  is `[:double_entry_ledger, :command, :dead_letter]`. The name is looked
  up among the captured events, so one that names no library event fails
  as such rather than waiting for an event that cannot arrive.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias DoubleEntryLedger.Features.Support.Telemetry

  step "a(n) {string} telemetry event is emitted", %{args: [name]} = context do
    event = event_name(name)
    ref = context.telemetry_ref

    assert_received {:telemetry_event, ^ref, ^event, _measurements, _metadata}
    context
  end

  defp event_name(name) do
    event = Enum.find(Telemetry.events(), &(event_words(&1) == name))
    assert event, "no captured telemetry event is named #{inspect(name)}"
    event
  end

  defp event_words([:double_entry_ledger | segments]) do
    Enum.map_join(segments, " ", &(&1 |> Atom.to_string() |> String.replace("_", " ")))
  end
end
