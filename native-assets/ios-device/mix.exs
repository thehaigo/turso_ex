defmodule TursoExIosDevice.MixProject do
  use Mix.Project

  def project do
    [
      app: :turso_ex_ios_device,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      description: "Prebuilt TursoEx native archive for iOS arm64 devices",
      package: [
        licenses: ["MIT"],
        links: %{"Turso Rust engine" => "https://github.com/tursodatabase/turso"},
        files: ["README.md", "LICENSE", "mix.exs", "priv/native"]
      ]
    ]
  end

  def application, do: []
end
