defmodule SootDevice.Health.Source do
  @moduledoc """
  The data source MobiusSmarts reads through (its `:source` option):
  `MobiusSmarts.Source` plus a per-metric *tolerance*.

  ## Why a tolerance

  MobiusSmarts sizes every threshold from the metric's own
  window-to-window noise and assumes the windows scatter independently
  around a level. A gauge polled on an idle device breaks that in two
  ways, both seen on a Raspberry Pi 3 A+ (the series is in
  `test/fixtures/health/`):

    * An almost constant gauge has almost no noise. The BEAM process
      count sat at 299 or 300 with a standard deviation of half a
      process, so one more process was a change of level: learning
      started again, and once a baseline was fitted the 300th process
      was a critical drift and the device's level `:degraded`.
    * BEAM memory moves in steps of a few megabytes as processes grow
      and are collected, with little noise in between. Each step reads
      as a change of level, so for three hours no baseline was fitted;
      the one that then was put the noise at 0.4 % of the level and
      reported the next 3 MB step as three critical findings.

  A tolerance states the size of change that is worth knowing about.
  `{:relative, 0.1}` is 10 % of the value, `{:absolute, 0.25}` is in the
  metric's unit.

  ## How it is applied (a workaround)

  MobiusSmarts has no setting for a smallest change worth reporting, so
  this module supplies one through the documented `:source` seam. Each
  window MobiusSmarts sees has the tolerance added to or subtracted
  from its average, and its spread widened to match. The sign follows
  the Thue-Morse sequence over the window's end time (shifted per
  metric): it never repeats more than twice in a row, cancels over
  pairs of consecutive windows, and has no period. So a window looks the same at
  every pass, the average of the series is unchanged, and the pattern
  on its own can never look like a jump, a shift or a drift. What
  Mobius stores and what is uploaded are untouched.

  To MobiusSmarts the tolerance is then the metric's window-to-window
  noise, and its thresholds follow from it. With the default budget of
  one false alarm a week at one-minute windows, on a metric that is
  otherwise still:

    * a sustained change of half the tolerance or less is never
      reported;
    * the size of the tolerance: reported as a drift after about twenty
      windows;
    * twice the tolerance: as a shift and a drift within about seven;
    * beyond about 3.5 times the tolerance: as a jump after three.

  While a metric is still learning, a change of level of roughly twice
  the tolerance starts the count again. The values in a finding's
  message and evidence include the pattern, so they are off by up to
  the tolerance.

  Remove this once MobiusSmarts can take a per-metric minimum change
  itself (a patch that adds one, as a watch entry's `:min_change`, has
  been written for its author).

  Only the series read at the detection `resolution` are changed. The
  coarser series the trend projection reads (`trend_resolution`) and
  histograms pass through.
  """

  import Bitwise

  alias MobiusSmarts.Config
  alias MobiusSmarts.Source

  @type tolerance :: SootDevice.Health.tolerance()
  @type window :: Source.window()

  @doc false
  @spec register(atom(), Config.duration(), %{optional({String.t(), map()}) => tolerance()}) ::
          :ok
  def register(mobius_instance, resolution, tolerances) do
    :persistent_term.put(
      {__MODULE__, mobius_instance},
      %{resolution_ms: Config.ms(resolution), tolerances: tolerances}
    )
  end

  @doc "See `MobiusSmarts.Source.summary_series/3`."
  @spec summary_series(Mobius.metric_name(), map(), keyword()) ::
          Source.summary_series() | :empty
  def summary_series(metric_name, tags \\ %{}, opts \\ []) do
    {resolution, mobius_opts} = Keyword.pop(opts, :resolution)

    case Mobius.Data.summary_windows(metric_name, tags, mobius_opts) do
      {:ok, windows} ->
        windows
        |> Source.resample_windows(resolution)
        |> tolerate(metric_name, tags, resolution, opts[:mobius_instance] || :mobius)
        |> Source.from_summary_windows()

      {:error, :unavailable} ->
        :empty
    end
  end

  @doc "See `MobiusSmarts.Source.sketch/3`."
  @spec sketch(Mobius.metric_name(), map(), keyword()) ::
          {:ok, Mobius.DDSketch.t()} | {:error, term()}
  defdelegate sketch(metric_name, tags \\ %{}, opts \\ []), to: Source

  defp tolerate(windows, metric_name, tags, resolution, mobius_instance) do
    with %{resolution_ms: ms, tolerances: tolerances} <-
           :persistent_term.get({__MODULE__, mobius_instance}, nil),
         true <- resolution != :native and Config.ms(resolution) == ms,
         {:ok, tolerance} <- Map.fetch(tolerances, {metric_name, tags}) do
      apply_tolerance(windows, {metric_name, tags}, tolerance, div(ms, 1_000))
    else
      _none -> windows
    end
  end

  @doc """
  Apply `tolerance` to summary windows of `resolution_s` seconds.

  Pure: a window always comes back the same, whichever windows
  surround it.
  """
  @spec apply_tolerance([window()], term(), tolerance(), pos_integer()) :: [window()]
  def apply_tolerance(windows, key, tolerance, resolution_s) do
    offset = :erlang.phash2(key)

    Enum.map(windows, fn window ->
      amount = amount(tolerance, window.average)
      # The window's end: a window still filling carries the time of
      # its last report, and must not change sign as it fills.
      index = div(window.timestamp + resolution_s - 1, resolution_s)

      %{
        window
        | average: window.average + amount * thue_morse(index + offset),
          std_dev: widen(window.std_dev, window.reports, amount)
      }
    end)
  end

  defp amount({:relative, fraction}, average), do: fraction * abs(average)
  defp amount({:absolute, amount}, _average), do: amount * 1.0

  # The spread the window's reports would show had each carried
  # independent noise adding up to `amount` on their average. A window
  # of one report has no spread to widen.
  defp widen(std_dev, reports, _amount) when reports < 2, do: std_dev

  defp widen(std_dev, reports, amount),
    do: :math.sqrt(std_dev * std_dev + reports * amount * amount)

  # +1 or -1: the parity of the number of set bits of `index`.
  defp thue_morse(index), do: 1 - 2 * parity(index, 0)

  defp parity(0, acc), do: acc
  defp parity(index, acc), do: parity(index >>> 1, bxor(acc, index &&& 1))
end
