defmodule SootDevice.Transformers.VerifyTest do
  use ExUnit.Case, async: true

  # Compile a device module around `body` and return the DSL error it
  # raises, or "" when it compiles.
  defp errors(body) do
    name = "SootDevice.Transformers.VerifyTest.Device#{System.unique_integer([:positive])}"

    code = """
    defmodule #{name} do
      use SootDevice, contract_url: "https://x/c", enroll_url: "https://x/e", serial: "s"

      #{body}

      def read, do: %{}
    end
    """

    try do
      Code.compile_string(code)
      ""
    rescue
      e in Spark.Error.DslError -> Exception.message(e)
    end
  end

  defp telemetry(stream_body) do
    errors("""
    telemetry do
      stream :s do
        #{stream_body}
      end
    end
    """)
  end

  test "a valid device compiles without diagnostics" do
    assert telemetry("""
           report :batch, every: {1, :minute}, resolution: {10, :second}
           metric :x, :last_value
           sample interval: 500, source: &__MODULE__.read/0
           """) == ""
  end

  test "a stream must say how it reports" do
    assert telemetry("metric :x, :last_value") =~ "needs `report :batch` or `report :immediate`"
  end

  test "a batch stream needs a metric" do
    assert telemetry("report :batch") =~ "batch stream with no `metric`"
  end

  test "a batch stream cannot upload more often than its resolution" do
    assert telemetry("""
           report :batch, every: {30, :second}, resolution: {1, :minute}
           metric :x, :last_value
           """) =~ "uploads more often"
  end

  test "a batch resolution is a whole number of seconds" do
    assert telemetry("""
           report :batch, resolution: 1_500
           metric :x, :last_value
           """) =~ "not a whole number of seconds"
  end

  test "every: and resolution: do not apply to immediate streams" do
    assert telemetry("report :immediate, every: {1, :minute}") =~ "only apply to batch streams"
  end

  test "a field is set once" do
    assert telemetry("""
           report :immediate
           metric :x, :last_value
           constant :x, 1
           """) =~ "sets field :x more than once"
  end

  test "stat: is for summary metrics" do
    assert telemetry("""
           report :immediate
           metric :x, :counter, stat: :std_dev
           """) =~ "not a :summary metric"
  end

  test "stream names are unique" do
    assert errors("""
           telemetry do
             stream :s do
               report :immediate
             end

             stream :s do
               report :immediate
             end
           end
           """) =~ "declared more than once"
  end

  test "the health block is checked against MobiusSmarts at compile time" do
    assert errors("""
           health do
             watch "sensor.temperature", ceiling: 85.0
           end
           """) =~ "trend_resolution"

    assert errors("""
           health do
             options nonsense: true
           end
           """) =~ "unknown MobiusSmarts config keys"

    assert errors("""
           health do
             enabled? false
             options nonsense: true
           end
           """) == ""

    assert errors("""
           health do
             watch "sensor.temperature", tolerance: {:relative, 0}
           end
           """) =~ "the tolerance must be positive"

    assert errors("""
           health do
             watch "sensor.temperature", tolerance: {:absolute, 0.5}
           end
           """) == ""
  end

  describe "max_age" do
    test "is accepted on a :last_value metric, as a duration or :infinity" do
      assert telemetry("""
             report :batch, every: {5, :minute}, resolution: {1, :minute}
             metric :x, :last_value, max_age: {10, :minute}
             metric :y, :last_value, max_age: :infinity
             """) == ""
    end

    test "only applies to :last_value metrics" do
      assert telemetry("""
             report :batch
             metric :x, :counter, max_age: {10, :minute}
             """) =~ "sets `max_age:` on :x, which is not a :last_value metric"
    end

    test "cannot be shorter than the resolution" do
      assert telemetry("""
             report :batch, every: {5, :minute}, resolution: {1, :minute}
             metric :x, :last_value, max_age: {10, :second}
             """) =~ "`max_age:` on :x shorter than its resolution"
    end
  end
end
