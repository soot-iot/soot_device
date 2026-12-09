defmodule SootDevice.Health do
  @moduledoc """
  The device's health detection: a MobiusSmarts instance reading the
  device's Mobius history through `SootDevice.Health.Source`, and a
  plain-language reading of its status.

  ## What `health/1` reports for a metric

  `SootDevice.health/1` returns MobiusSmarts' status map. Each entry of
  `:metrics` describes one watched metric:

    * `:detection`
      * `:active` — a baseline is fitted and the detectors in
        `:detectors` run every window.
      * `:learning` — no baseline yet; see `:learning`.
      * `:unstable` — the count has started again at least three times
        and the analysis window (two hours by default) is full.
        MobiusSmarts has stopped estimating when it will be ready; a
        baseline is still fitted if the metric does hold still for
        `needed` windows.
      * `:blocked` — the data cannot be modelled (for example one report
        per window, so there is no spread to measure).
    * `:learning`, while there is no baseline:
      * `needed` — how many consecutive steady windows a baseline needs
        (`min_baseline_windows`, 60 by default).
      * `windows` — how many steady windows there are so far: the
        windows since the start, the last reporting gap or the last
        change of level, whichever is latest. Detection starts when this
        reaches `needed`.
      * `seen` — all the windows in view, steady or not. It can exceed
        `needed` for as long as you like without a baseline being
        fitted; only `windows` counts.
      * `reason` — `:insufficient` (not enough windows yet since the
        start or a gap), `:unsettled` (the level changed `windows`
        windows ago and the count started again), `:trending` (still
        rising or falling), `:no_data`.
      * `stalls` — how many times `windows` has gone backwards, that is
        how often the count started again.
      * `eta_s` — `(needed - windows) × resolution`: the earliest the
        baseline can be fitted, which is when it will be fitted only if
        the level does not change again. With `stalls` above zero, read
        it as "not before".
    * `:explanation` — the above in a sentence (added by soot_device).

  `:detectors` lists what is armed: `:jump`, `:shift` and `:drift` need
  the baseline; `:departure` replaces them for a metric that has been
  exactly constant; `:trend` runs when the watch has a ceiling or floor;
  `:changepoint` is a retrospective hourly sweep that only records
  observations.

  ## Across a restart

  MobiusSmarts keeps baselines in memory only. After a restart it fits
  them again from the history Mobius saved, at its first pass, which
  succeeds at once only if (a) the history was saved (on a clean
  shutdown, otherwise at the last autosave, 15 minutes apart by
  default), (b) the device was away for less than three windows, so the
  series has no reporting gap, and (c) the metric looks the same after
  the restart as before. A longer absence costs the whole learning
  period again; so does a metric that takes time to level off after
  boot, as BEAM memory does.
  """

  alias SootDevice.Health.Source

  @type tolerance :: {:relative, number()} | {:absolute, number()}

  @doc false
  def child_spec(opts) do
    %{id: MobiusSmarts, start: {__MODULE__, :start_link, [opts]}, type: :supervisor}
  end

  @doc """
  Start MobiusSmarts for a device. Options: `:name`, `:config` (a
  `MobiusSmarts.Config` keyword list) and `:tolerances`
  (`%{{metric, tags} => tolerance}`), which `SootDevice.Health.Source`
  applies.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    config = Keyword.fetch!(opts, :config)
    smarts = MobiusSmarts.Config.new!(config)

    Source.register(
      smarts.mobius_instance,
      smarts.resolution,
      Keyword.get(opts, :tolerances, %{})
    )

    MobiusSmarts.start_link(name: Keyword.fetch!(opts, :name), config: config)
  end

  @doc """
  Add an `:explanation` sentence to every metric entry of a MobiusSmarts
  status map. `resolution_s` is the window width in seconds.
  """
  @spec explain(map(), pos_integer()) :: map()
  def explain(%{metrics: metrics} = status, resolution_s) do
    %{status | metrics: Enum.map(metrics, &Map.put(&1, :explanation, sentence(&1, resolution_s)))}
  end

  defp sentence(%{detection: :active, detectors: detectors}, _resolution_s) do
    if :departure in detectors do
      "Active. The metric has been exactly constant, so any sustained change of value is " <>
        "reported."
    else
      "Active: compared with its baseline every window."
    end
  end

  defp sentence(%{detection: :unstable, learning: learning}, resolution_s) do
    "Not watched: the level has changed #{learning.stalls} times and never held for " <>
      "#{span(learning.needed, resolution_s)}. It cannot be baselined at this resolution; " <>
      "give the watch a tolerance or a coarser resolution."
  end

  defp sentence(%{detection: :blocked}, _resolution_s) do
    "Not watched: the data has nothing to model (a window needs at least two reports)."
  end

  defp sentence(%{learning: %{reason: :no_data}}, _resolution_s) do
    "Waiting for data: Mobius has no windows for this metric yet."
  end

  defp sentence(%{learning: %{reason: :insufficient} = learning}, resolution_s) do
    "Learning: #{learning.windows} of #{learning.needed} windows collected; detection " <>
      "starts in about #{span(learning.needed - learning.windows, resolution_s)} if the " <>
      "metric holds steady."
  end

  defp sentence(%{learning: %{reason: :unsettled} = learning}, resolution_s) do
    "Learning: the level changed #{span(learning.windows, resolution_s)} ago and the " <>
      "count started again#{restarts(learning)}. It needs " <>
      "#{span(learning.needed, resolution_s)} without a change, so not before " <>
      "#{span(learning.needed - learning.windows, resolution_s)} from now."
  end

  defp sentence(%{learning: %{reason: :trending} = learning}, resolution_s) do
    "Learning: the metric is still rising or falling#{restarts(learning)}; a baseline is " <>
      "fitted once it has been level for #{span(learning.needed, resolution_s)}."
  end

  defp sentence(_entry, _resolution_s), do: "Learning."

  defp restarts(%{stalls: stalls}) when stalls > 1, do: " (#{stalls} restarts so far)"
  defp restarts(_learning), do: ""

  defp span(windows, resolution_s) do
    seconds = max(windows, 0) * resolution_s

    cond do
      seconds < 120 -> "#{seconds} s"
      seconds < 7_200 -> "#{div(seconds, 60)} min"
      true -> "#{Float.round(seconds / 3_600, 1)} h"
    end
  end
end
