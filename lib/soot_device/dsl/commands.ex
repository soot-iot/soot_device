defmodule SootDevice.Dsl.Commands do
  @moduledoc false

  defmodule Handle do
    @moduledoc false
    defstruct [:name, :handler, :payload_format, :qos, :topic, __spark_metadata__: nil]
    @type t :: %__MODULE__{}
  end

  @handle %Spark.Dsl.Entity{
    name: :handle,
    target: __MODULE__.Handle,
    args: [:name, :handler],
    schema: [
      name: [type: :atom, required: true],
      handler: [type: :any, required: true],
      payload_format: [
        type: {:in, [:json, :binary, :empty]},
        default: :binary
      ],
      qos: [type: {:in, [0, 1, 2]}, default: 1],
      topic: [
        type: :string,
        doc:
          "The topic the command arrives on. Defaults to " <>
            "`tenants/_/devices/<serial>/cmd/<name>`, a placeholder with a literal `_` " <>
            "for the tenant; set it to the backend's real topic."
      ]
    ]
  }

  @section %Spark.Dsl.Section{
    name: :commands,
    describe: "Command handlers wired into the dispatcher at start.",
    entities: [@handle]
  }

  def section, do: @section
end
