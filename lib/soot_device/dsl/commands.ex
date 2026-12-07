defmodule SootDevice.Dsl.Commands do
  @moduledoc false

  defmodule Handle do
    @moduledoc false
    defstruct [:name, :handler, __spark_metadata__: nil]
    @type t :: %__MODULE__{}
  end

  @handle %Spark.Dsl.Entity{
    name: :handle,
    target: __MODULE__.Handle,
    args: [:name, :handler],
    schema: [
      name: [
        type: :atom,
        required: true,
        doc: "The command's name, as the backend declares it."
      ],
      handler: [
        type: :any,
        required: true,
        doc:
          "`(payload, meta) -> :ok | {:reply, term} | {:error, reason}`. The payload " <>
            "arrives decoded in the command's declared format; a reply is encoded in " <>
            "its declared reply format."
      ]
    ]
  }

  @section %Spark.Dsl.Section{
    name: :commands,
    describe: """
    Handlers for the commands the backend sends this device, by name.

    Everything else about a command comes from the contract bundle
    (`commands.json`): its topic, QoS, payload format, and whether and
    in which format it is answered. A handler whose command the bundle
    does not list is not subscribed anywhere, and a bundle command
    without a handler goes unanswered; both are logged as warnings.
    """,
    entities: [@handle]
  }

  def section, do: @section
end
