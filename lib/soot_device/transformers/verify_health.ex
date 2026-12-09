defmodule SootDevice.Transformers.VerifyHealth do
  @moduledoc """
  Builds the MobiusSmarts configuration the `health` block describes at
  compile time, so a value MobiusSmarts would reject at boot (an
  unknown key, a ceiling without `trend_resolution`, a budget shorter
  than the resolution) is a compile error instead, as is a `watch`
  tolerance that is not positive. (A transformer rather than a Spark
  verifier, whose failures are only warnings.)
  """

  use Spark.Dsl.Transformer

  alias Spark.Error.DslError

  @impl true
  def transform(dsl_state) do
    for {{metric, _tags}, {_kind, amount} = tolerance} <-
          SootDevice.Runtime.health_tolerances(dsl_state),
        amount <= 0 do
      raise ArgumentError,
            "watch #{inspect(metric)}: the tolerance must be positive, got: #{inspect(tolerance)}"
    end

    case SootDevice.Runtime.health_config(dsl_state) do
      nil ->
        {:ok, dsl_state}

      config ->
        _ = MobiusSmarts.Config.new!(config)
        {:ok, dsl_state}
    end
  rescue
    e in ArgumentError ->
      {:error,
       DslError.exception(
         module: Spark.Dsl.Transformer.get_persisted(dsl_state, :module),
         path: [:health],
         message: Exception.message(e)
       )}
  end
end
