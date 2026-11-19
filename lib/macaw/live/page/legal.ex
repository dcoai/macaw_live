defmodule Macaw.Live.Page.Legal do
  @moduledoc false
  # The current legal values an event's writes are checked against (spec/01 §5 step 3,
  # macaw spec/07 §2.2): a state declaring `values_from` takes only the values its source
  # holds now, so `Macaw.State.apply/3` judges a write to it against `legal:` and refuses
  # one with none given (`{:unchecked, :values_from}`). The page reads them before it
  # applies, for the names the event's actions write (`Macaw.State.writes/2`) and no
  # others: `Macaw.Surface.legal/3` with those `names:` (macaw#456), so each affected
  # `"source.field"` is read once, through the host's source with the page's viewer, a
  # written state with no `values_from` answers no entry, and a state the event doesn't
  # write costs nothing. A written name `legal/3` answered no entry for declares no
  # `values_from`, which its surface's validation fixed, so the page keeps it in the
  # surface's `plain` and never asks for it again: an event writing only such states makes
  # no call. The same values travel with the event to the owners of the scopes the page
  # doesn't hold, which judge their writes against them (spec/04 §4, §5).

  @doc false
  # The states an event's actions write (`Macaw.State.writes/2`), by identity: `[]` for
  # an event no cell of the state declares, which `Macaw.State.apply/3` then reports. The
  # standard writes, `selection` and `window`, aren't actions and aren't in it.
  @spec writes(Macaw.State.t(), Macaw.Data.Event.t()) :: [{atom(), String.t() | nil, String.t()}]
  def writes(state, event) do
    case Macaw.State.writes(state, event) do
      {:ok, writes} -> writes
      {:error, _faults} -> []
    end
  end

  @doc false
  # `{:ok, legal, held}`: `legal` by name, a set each, `%{}` when `writes` touch no
  # `values_from` state, and `held` with the written names `legal/3` answered no entry for
  # added to its `plain`; or `{:error, faults}`, a state whose values can't be read now,
  # at `[:state, name, :values_from]`. A name already `plain` isn't asked again.
  @spec read(map(), [{atom(), String.t() | nil, String.t()}], DateTime.t()) ::
          {:ok, %{String.t() => MapSet.t()}, map()} | {:error, [Macaw.Layers.Fault.t(), ...]}
  def read(%{plain: plain} = held, writes, now) do
    case for(
           {_scope, _instance, name} <- writes,
           not MapSet.member?(plain, name),
           uniq: true,
           do: name
         ) do
      [] ->
        {:ok, %{}, held}

      names ->
        with {:ok, legal} <-
               Macaw.Surface.legal(held.validated, [now: now] ++ env(held.env), names: names) do
          plain = for name <- names, not is_map_key(legal, name), into: plain, do: name
          {:ok, legal, %{held | plain: plain}}
        end
    end
  end

  # The env keys a check reads that the page holds, so one the host left out takes
  # `legal/3`'s default.
  defp env(env) do
    for key <- [:sources, :viewer, :timeout],
        {:ok, value} <- [Keyword.fetch(env, key)],
        do: {key, value}
  end
end
