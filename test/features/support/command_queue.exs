defmodule DoubleEntryLedger.Features.Support.CommandQueue do
  @moduledoc """
  Starts the processes an `InstanceProcessor` needs for every scenario.

  `start_command_queue: false` in the test config keeps
  `CommandQueue.Supervisor` down, so nothing discovers enqueued work on
  its own: a step starts the processor itself (see
  `AsyncCommandProcessingSteps`). The processor registers under
  `CommandQueue.Registry` and runs its worker tasks under
  `CommandQueue.WorkerSupervisor`, which the queue supervisor would
  otherwise own; both are started here under the test supervisor, the
  way `InstanceProcessorTest` does it. They are globally named, so an
  `@async` feature would need its own arrangement.
  """

  use Cucumber.Hooks

  before_scenario context do
    ExUnit.Callbacks.start_supervised!(
      {Registry, keys: :unique, name: DoubleEntryLedger.CommandQueue.Registry}
    )

    ExUnit.Callbacks.start_supervised!(
      {Task.Supervisor, name: DoubleEntryLedger.CommandQueue.WorkerSupervisor}
    )

    {:ok, context}
  end
end
