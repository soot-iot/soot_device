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
    describe: """
    Device-shadow handlers and reported-state schedule.

    The shadow's topics, QoS, retain flags, payload format and the
    lists of desired and reported attributes come from the contract
    bundle (`shadow.json`). Without a shadow in the bundle nothing is
    synchronised.
    """,
    schema: [
      resource: [
        type: {:or, [:string, :atom]},
        doc:
          "The backend resource whose shadow declaration this device uses " <>
            "(`\"MyApp.DeviceShadow\"`), for a bundle that declares more than one. " <>
            "With a single declaration that one is used."
      ]
    ],
    entities: [@on_change, @report]
  }

  def section, do: @section
end
