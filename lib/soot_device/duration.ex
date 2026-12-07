defmodule SootDevice.Duration do
  @moduledoc """
  Durations as the DSL writes them: a positive integer of milliseconds,
  or `{count, unit}` with unit `:second`, `:minute`, `:hour`, `:day` or
  `:week`.
  """

  @units [second: 1_000, minute: 60_000, hour: 3_600_000, day: 86_400_000, week: 604_800_000]

  @type t :: pos_integer() | {pos_integer(), :second | :minute | :hour | :day | :week}

  @doc "The `Spark.Options` type for a duration option."
  @spec type() :: term()
  def type do
    {:or, [:pos_integer, {:tuple, [:pos_integer, {:in, Keyword.keys(@units)}]}]}
  end

  @doc "Milliseconds in `duration`."
  @spec to_ms(t()) :: pos_integer()
  def to_ms(ms) when is_integer(ms) and ms > 0, do: ms
  def to_ms({n, unit}) when is_integer(n) and n > 0, do: n * Keyword.fetch!(@units, unit)
end
