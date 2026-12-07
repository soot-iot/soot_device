defmodule SootDevice.Dsl.Topics do
  @moduledoc false

  defmodule OnMessage do
    @moduledoc false
    defstruct [:name, :handler, __spark_metadata__: nil]
    @type t :: %__MODULE__{}
  end

  @on_message %Spark.Dsl.Entity{
    name: :on_message,
    target: __MODULE__.OnMessage,
    args: [:name, :handler],
    schema: [
      name: [
        type: :atom,
        required: true,
        doc: "The topic's name: the `as` of the backend's `topic` declaration."
      ],
      handler: [
        type: :any,
        required: true,
        doc:
          "`(payload, meta) -> any`. The payload arrives decoded in the topic's " <>
            "declared format; `meta` has `:name`, `:topic` and `:message`."
      ]
    ]
  }

  @section %Spark.Dsl.Section{
    name: :topics,
    describe: """
    Handlers for the plain topics the backend declares for its devices
    (`topic ..., as: :name, direction: :inbound` in an `AshMqtt.Resource`),
    by name.

    Everything else about a topic comes from the contract bundle
    (`topics.json`): its pattern, QoS, retain flag and payload format.
    A handler whose topic the bundle does not list, or lists as
    outbound, is not subscribed anywhere; a warning says so.

    Publishing needs no declaration: `MyDevice.publish(:name, payload)`.
    """,
    entities: [@on_message]
  }

  def section, do: @section
end
