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

  Captured events wait in the scenario's mailbox until a step takes
  them, so "no telemetry events have been observed" discards those the
  setup caused; a later assertion then sees only what the `When` emitted.
  "The event" is the one the latest plain `a(n) {string} telemetry event
  is emitted` step took, its metadata kept as `:telemetry_metadata`.
  "That trace context" is the one the scenario submitted its command
  with, kept as `:trace_context`.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias DoubleEntryLedger.Features.Support.Telemetry
  alias DoubleEntryLedger.Stores.InstanceStore

  step "no telemetry events have been observed( since)", context do
    discard_events(context.telemetry_ref)
    context
  end

  # `:telemetry` catches the raise, logs it and detaches the handler, so
  # the handler fails on the first event the scenario emits.
  step "a telemetry handler that raises on every event", context do
    handler_id = "cucumber-raising-telemetry-#{inspect(make_ref())}"

    :ok =
      :telemetry.attach_many(handler_id, Telemetry.events(), &__MODULE__.raise_on_event/4, nil)

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler_id) end)
    Map.put(context, :raising_handler_id, handler_id)
  end

  # `:telemetry` detaches a handler the first time it raises, so a handler
  # still attached never ran or never raised.
  step "the raising telemetry handler has been detached", context do
    handler_id = context.raising_handler_id
    refute Enum.any?(:telemetry.list_handlers([]), &(&1.id == handler_id))
    context
  end

  step "a(n) {string} telemetry event is emitted", %{args: [name]} = context do
    event = event_name(name)
    ref = context.telemetry_ref

    assert_received {:telemetry_event, ^ref, ^event, _measurements, metadata}
    Map.put(context, :telemetry_metadata, metadata)
  end

  # The instance created event identifies the instance by id only.
  step "a(n) {string} telemetry event is emitted for {string}",
       %{args: [name, address]} = context do
    event = event_name(name)
    ref = context.telemetry_ref
    instance = InstanceStore.get_by_address(address)
    assert instance != nil, "no ledger instance #{inspect(address)}"
    instance_id = instance.id

    assert_received {:telemetry_event, ^ref, ^event, _measurements, %{instance_id: ^instance_id}}

    context
  end

  step "a(n) {string} telemetry event is emitted with status {atom}",
       %{args: [name, status]} = context do
    event = event_name(name)
    ref = context.telemetry_ref

    assert_received {:telemetry_event, ^ref, ^event, _measurements, %{status: ^status}}
    context
  end

  step "{string} and {string} telemetry events are emitted",
       %{args: [first, second]} = context do
    ref = context.telemetry_ref
    first_event = event_name(first)
    second_event = event_name(second)

    assert_received {:telemetry_event, ^ref, ^first_event, _measurements, _metadata}
    assert_received {:telemetry_event, ^ref, ^second_event, _measurements, _metadata}
    context
  end

  step "the event names the account type {atom}", %{args: [type]} = context do
    assert %{type: ^type} = context.telemetry_metadata
    context
  end

  step "the {string} telemetry event carries that trace context", %{args: [name]} = context do
    event = event_name(name)
    ref = context.telemetry_ref
    trace_context = context.trace_context

    assert_received {:telemetry_event, ^ref, ^event, _measurements,
                     %{trace_context: ^trace_context}}

    context
  end

  @doc false
  def raise_on_event(event, _measurements, _metadata, _config) do
    raise "telemetry handler failure on #{inspect(event)}"
  end

  defp discard_events(ref) do
    receive do
      {:telemetry_event, ^ref, _event, _measurements, _metadata} -> discard_events(ref)
    after
      0 -> :ok
    end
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
