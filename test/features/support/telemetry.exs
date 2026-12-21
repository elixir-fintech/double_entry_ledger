defmodule DoubleEntryLedger.Features.Support.Telemetry do
  @moduledoc """
  Captures the library's telemetry events for every scenario.

  `:telemetry` handlers attach to exact event names, and a scenario only
  names the event it expects after the action that emits it, so the
  handler is attached before the scenario starts. Events arrive in the
  scenario's mailbox as `{:telemetry_event, ref, event, measurements,
  metadata}`, the shape `DoubleEntryLedger.RepoCase.attach_telemetry/1`
  uses; `:telemetry_ref` in the context tells this scenario's events
  apart from those of any other handler.

  The list mirrors the events documented in `DoubleEntryLedger.Telemetry`.
  """

  use Cucumber.Hooks
  import ExUnit.Assertions, only: [assert: 2]

  alias DoubleEntryLedger.RepoCase

  @events [
    [:double_entry_ledger, :command, :process, :start],
    [:double_entry_ledger, :command, :process, :stop],
    [:double_entry_ledger, :command, :process, :exception],
    [:double_entry_ledger, :command, :enqueue],
    [:double_entry_ledger, :command, :claim],
    [:double_entry_ledger, :command, :retry],
    [:double_entry_ledger, :command, :dead_letter],
    [:double_entry_ledger, :command, :recovered],
    [:double_entry_ledger, :command, :idempotency_hit],
    [:double_entry_ledger, :occ, :retry],
    [:double_entry_ledger, :transaction, :created],
    [:double_entry_ledger, :transaction, :posted],
    [:double_entry_ledger, :transaction, :archived],
    [:double_entry_ledger, :account, :created],
    [:double_entry_ledger, :account, :updated],
    [:double_entry_ledger, :instance, :created],
    [:double_entry_ledger, :batch, :processed],
    [:double_entry_ledger, :instance_processor, :start],
    [:double_entry_ledger, :instance_processor, :stop],
    [:double_entry_ledger, :instance_processor, :cleanup_stalled],
    [:double_entry_ledger, :lease, :acquired],
    [:double_entry_ledger, :lease, :renewed],
    [:double_entry_ledger, :lease, :lost],
    [:double_entry_ledger, :lease, :released]
  ]

  @doc "The events every scenario captures, as `:telemetry` names them."
  @spec events() :: [[atom()]]
  def events, do: @events

  @doc """
  The captured event a step names by its words after the library prefix,
  an underscore in a segment read as a space: "account updated" is
  `[:double_entry_ledger, :account, :updated]`. A name that matches no
  captured event fails the step as such, rather than leaving it to wait
  for an event that cannot arrive.
  """
  @spec event_named(String.t()) :: [atom()]
  def event_named(name) do
    event = Enum.find(@events, &(event_words(&1) == name))
    assert event, "no captured telemetry event is named #{inspect(name)}"
    event
  end

  defp event_words([:double_entry_ledger | segments]) do
    Enum.map_join(segments, " ", &(&1 |> Atom.to_string() |> String.replace("_", " ")))
  end

  before_scenario context do
    ref = make_ref()
    handler_id = "cucumber-telemetry-#{inspect(ref)}"

    :ok =
      :telemetry.attach_many(
        handler_id,
        @events,
        &RepoCase.forward_telemetry/4,
        %{test_pid: self(), ref: ref}
      )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler_id) end)

    {:ok, Map.put(context, :telemetry_ref, ref)}
  end
end
