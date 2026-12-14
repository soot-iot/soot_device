defmodule SootDevice.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/soot-iot/soot_device"

  def project do
    [
      app: :soot_device,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      consolidate_protocols: Mix.env() == :prod,
      deps: deps(),
      description: description(),
      package: package(),
      source_url: @source_url,
      docs: docs(),
      aliases: aliases(),
      dialyzer: [
        plt_add_apps: [:mix, :ex_unit],
        plt_core_path: "priv/plts",
        plt_local_path: "priv/plts",
        ignore_warnings: ".dialyzer_ignore.exs",
        list_unused_filters?: true
      ],
      usage_rules: [
        file: "AGENTS.md",
        usage_rules: [:spark, :igniter, :usage_rules]
      ]
    ]
  end

  defp aliases do
    [
      format: "format --migrate",
      credo: "credo --strict",
      sobelow: "sobelow --config",
      # GHSA-w4f7-4cxr-rv3c covers cowboy < 2.16.0 and gun < 2.4.0.
      # mix_audit applies both ranges to either package, so it flags the
      # patched gun 2.9 that emqtt (from soot_device_protocol) pulls in.
      # Drop the ignore once mix_audit matches the range per package.
      "deps.audit": "deps.audit --ignore-advisory-ids GHSA-w4f7-4cxr-rv3c"
    ]
  end

  def application do
    [
      extra_applications: [:logger]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp description do
    "Declarative DSL on top of soot_device_protocol: a single `device do …` block expands into a configured supervisor."
  end

  defp package do
    [
      licenses: ["MIT"],
      files: ~w(lib priv/templates .formatter.exs mix.exs README* LICENSE* CHANGELOG*),
      links: %{"GitHub" => @source_url}
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      extras: ["README.md"]
    ]
  end

  defp deps do
    [
      {:spark, "~> 2.7"},
      {:soot_device_protocol, github: "soot-iot/soot_device_protocol", branch: "main"},
      # The on-device store (also a dependency of soot_device_protocol
      # and mobius_smarts, which both track main).
      {:mobius, github: "mobius-home/mobius", branch: "main"},
      {:telemetry, "~> 1.4"},
      {:telemetry_metrics, "~> 1.2"},
      # On-device health detection over the Mobius history. Pulls in nx
      # (pure Elixir with the default binary backend). mobius_smarts
      # requires `nx ~> 0.7`, so nx stays at 0.13.1 (and complex at
      # 0.7.0) although nx 1.1.0 exists; this suite passes on nx 1.1.0
      # with an override, so the requirement in mobius_smarts can go up.
      {:mobius_smarts, github: "lawik/mobius_smarts", branch: "main"},
      # Optional installer tooling — only loaded when the consumer is
      # running `mix igniter.install soot_device`.
      {:igniter, "~> 0.9", optional: true},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: [:dev], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.19", only: [:dev, :test], runtime: false},
      {:usage_rules, "~> 1.3", only: [:dev], runtime: false}
    ]
  end
end
