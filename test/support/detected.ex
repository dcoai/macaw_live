defmodule Macaw.Live.Test.Detected do
  @moduledoc false
  # A change detector (macaw_data's `Macaw.Data.Source.Detector`, spec/03 §7.1) a test
  # drives: each `detect/2` reports the slot ranges it was asked to `notify:` as
  # `{:detected, ranges}` and answers the notices queued in the public table `inbox:`
  # (`queue/2`), or `{:error, reason, state}` for a queued `{:fail, reason}`.
  @behaviour Macaw.Data.Source.Detector

  @impl true
  def init(_source, _context, opts) do
    with {:ok, opts} <-
           Macaw.Data.Options.known(opts, name: nil, axis: nil, inbox: nil, notify: nil),
         do: {:ok, Map.new(opts)}
  end

  @impl true
  def detect(state, ranges) do
    if state.notify, do: send(state.notify, {:detected, ranges})

    case :ets.take(state.inbox, :queued) do
      [{:queued, {:fail, reason}}] -> {:error, reason, state}
      [{:queued, notices}] -> {:ok, notices, state}
      [] -> {:ok, [], state}
    end
  end

  @impl true
  def sees(_state), do: :all

  # The notices (or a `{:fail, reason}`) the next `detect/2` answers.
  def queue(inbox, notices), do: true = :ets.insert(inbox, {:queued, notices})
end
