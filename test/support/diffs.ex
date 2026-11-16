defmodule Macaw.Live.Test.Diffs do
  @moduledoc false
  # The diffs a LiveView sends its client, read by tracing what its process sends during
  # one action: every payload that carries a diff, as LiveView's channel encodes it. No
  # sleep: the action's own reply (render_click/2, render/1) is the synchronization, and
  # the trace's messages precede it in the mailbox.

  @doc false
  # The diffs `view`'s process sent while `fun` ran, in order, and `fun`'s result.
  def during(view, fun) do
    pid = view.pid
    :erlang.trace(pid, true, [:send])
    result = fun.()
    # A round trip after the action: every send it caused is traced before this answers.
    _ = :sys.get_state(pid)
    :erlang.trace(pid, false, [:send])
    {collect(pid, []), result}
  end

  defp collect(pid, acc) do
    receive do
      {:trace, ^pid, :send, message, _to} -> collect(pid, diff(message, acc))
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp diff(%Phoenix.Socket.Message{event: "diff", payload: payload}, acc), do: [payload | acc]
  defp diff(%Phoenix.Socket.Reply{payload: %{diff: diff}}, acc), do: [diff | acc]
  defp diff(_other, acc), do: acc

  @doc false
  # The ids of the components a diff carries, by their cid, and the components themselves.
  def components(diffs),
    do: diffs |> Enum.flat_map(&Map.keys(Map.get(&1, :c, %{}))) |> Enum.uniq()

  @doc false
  # Whether any diff re-renders the LiveView's own template (anything but components).
  def parent?(diffs), do: Enum.any?(diffs, &(map_size(Map.drop(&1, [:c, :title])) > 0))
end
