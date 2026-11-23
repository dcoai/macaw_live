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
  #
  # A declared view control (macaw spec/05 §6.7, `Macaw.Control`) offers its states'
  # current legal values, which `Macaw.Surface.cell/4` takes as `legal:` (spec/01 §5.3).
  # The page reads them with the same lookup, once a turn: the names the turn's write
  # check read are handed on to its render, and the render reads only the offered names
  # still missing. The offered names are the validated surface's own, a control cell's
  # `choices` among its `offered`, so a surface with no control offering a `values_from`
  # state reads nothing for its renders. A delivery of a source an offered state reads
  # renders its controls again with their values read anew.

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
  # at `[:state, name, :values_from]`. A name already `plain` isn't asked again, and a
  # visitor's overlay a write changes (`{:overlay, source}`, macaw spec/13 §3.3) is no
  # state and has no legal values to read.
  @spec read(map(), [{atom(), String.t() | nil, String.t()}], DateTime.t()) ::
          {:ok, %{String.t() => MapSet.t()}, map()} | {:error, [Macaw.Layers.Fault.t(), ...]}
  def read(%{plain: plain} = held, writes, now) do
    case for(
           {_scope, _instance, name} <- writes,
           is_binary(name),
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

  @doc false
  # The `values_from` states the named cells' controls offer (spec/01 §5.3, macaw spec/05
  # §6.7), each once, read from what the validated surface declares of them: a control
  # cell's `choices` among its `offered` names. A surface no control offers such a state
  # on answers `[]` at once, so a page with no controls reads nothing for its renders.
  @spec offered(Macaw.Surface.Validated.t(), [String.t()]) :: [String.t()]
  def offered(%Macaw.Surface.Validated{offered: []}, _names), do: []

  def offered(%Macaw.Surface.Validated{} = validated, names) do
    for name <- names,
        %{choices: [_ | _] = choices} <- [Map.fetch!(validated.cells, name)],
        %{state: state} <- choices,
        state in validated.offered,
        uniq: true,
        do: state
  end

  @doc false
  # The legal values the named cells' controls offer, completing `legal`, what the turn
  # read already: the event's write check reads its written states first, and a control
  # rendered in the same turn reads only the offered names it didn't (spec/01 §5.3). One
  # `Macaw.Surface.legal/3` with those `names:`; when reading them together fails, each
  # alone, so a source that can't answer leaves only its own controls without values,
  # which draw `loading`, as `Macaw.Surface.render/2` reads them.
  @spec offer(map(), [String.t()], DateTime.t(), %{String.t() => MapSet.t()}) ::
          %{String.t() => MapSet.t()}
  def offer(held, names, now, legal) do
    case for(name <- offered(held.validated, names), not is_map_key(legal, name), do: name) do
      [] ->
        legal

      missing ->
        env = [now: now] ++ env(held.env)

        case Macaw.Surface.legal(held.validated, env, names: missing) do
          {:ok, read} ->
            Map.merge(legal, read)

          {:error, _faults} ->
            for name <- missing,
                {:ok, one} <- [Macaw.Surface.legal(held.validated, env, names: [name])],
                reduce: legal,
                do: (acc -> Map.merge(acc, one))
        end
    end
  end

  @doc false
  # The control cells of a surface offering a state whose `values_from` reads one of
  # `sources`: the cells a delivery of those sources renders again with their values read
  # anew (spec/01 §5.3). `[]` at once for a surface with no such control.
  @spec controls(Macaw.Surface.Validated.t(), [String.t()]) :: [String.t()]
  def controls(%Macaw.Surface.Validated{offered: []}, _sources), do: []

  def controls(%Macaw.Surface.Validated{} = validated, sources) do
    read =
      for state <- validated.offered,
          [source, _field] = String.split(Map.fetch!(validated.state, state).values_from, "."),
          source in sources,
          do: state

    case read do
      [] ->
        []

      read ->
        for name <- validated.order,
            %{choices: [_ | _] = choices} <- [Map.fetch!(validated.cells, name)],
            Enum.any?(choices, &(&1.state in read)),
            do: name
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
