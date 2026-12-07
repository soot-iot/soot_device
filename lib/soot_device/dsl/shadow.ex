defmodule SootDevice.Dsl.Shadow do
  @moduledoc false

  defmodule OnChange do
    @moduledoc false
    defstruct [:key, :handler, __spark_metadata__: nil]
    @type t :: %__MODULE__{key: atom(), handler: term()}
  end

  defmodule Report do
    @moduledoc false
    defstruct [:key, :value, :every, __spark_metadata__: nil]
    @type t :: %__MODULE__{key: atom(), value: term(), every: term()}
  end

  @on_change %Spark.Dsl.Entity{
    name: :on_change,
    target: __MODULE__.OnChange,
    args: [:key, :handler],
    schema: [
      key: [type: :atom, required: true],
      handler: [type: :any, required: true]
    ]
  }

  @report %Spark.Dsl.Entity{
    name: :report,
    target: __MODULE__.Report,
    args: [:key],
    schema: [
      key: [type: :atom, required: true],
      value: [
        type: :any,
        required: true,
        doc: "The reported value, or a zero-arity function returning it."
      ],
      every: [
        type: SootDevice.Duration.type(),
        doc: "Report again on this interval. Without it the value is reported once at start."
      ]
    ]
  }

  @section %Spark.Dsl.Section{
    name: :shadow,
    describe: "Device-shadow handlers and reported-state schedule.",
    schema: [
      base_topic: [
        type: :string,
        doc:
          "The shadow base topic (`/desired`, `/delta` and `/reported` are appended). " <>
            "Defaults to `tenants/_/devices/<serial>/shadow`, a placeholder with a " <>
            "literal `_` for the tenant: the device knows neither its tenant nor the " <>
            "backend's topic patterns, so set this to the backend's real topic."
      ],
      qos: [type: {:in, [0, 1, 2]}, default: 1],
      retain: [type: :boolean, default: false]
    ],
    entities: [@on_change, @report]
  }

  def section, do: @section
end
