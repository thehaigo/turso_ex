defmodule TursoEx.MixProject do
  use Mix.Project

  @version "0.1.0"

  def project do
    [
      app: :turso_ex,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      description: "Elixir DBConnection and Ecto bindings for the official Turso Rust engine",
      package: package(),
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:crypto, :logger, :public_key], mod: {TursoEx.Application, []}]
  end

  defp deps do
    [
      {:db_connection, "~> 2.7"},
      {:ecto_sql, "~> 3.13", optional: true},
      {:rustler, "~> 0.38", runtime: false},
      {:ex_doc, "~> 0.38", only: :dev, runtime: false}
    ]
  end

  defp package do
    [
      licenses: ["MIT", "MPL-2.0"],
      links: %{"Turso Rust engine" => "https://github.com/tursodatabase/turso"},
      files: [
        ".formatter.exs",
        "README.md",
        "LICENSE",
        "THIRD_PARTY_NOTICES.md",
        "mix.exs",
        "lib",
        "docs",
        "native/turso_ex/Cargo.toml",
        "native/turso_ex/Cargo.lock",
        "native/turso_ex/src",
        "native/turso_ex/vendor/turso",
        "native/turso_ex/vendor/turso_sync_engine",
        "native/turso_ex/UPSTREAM.md",
        "priv/native/libturso_ex.so",
        "priv/native/native-artifact.manifest",
        "priv/native/cacert.pem",
        "priv/native/SHA256SUMS",
        "scripts/build-native.sh",
        "scripts/build-platform-target.sh",
        "scripts/native-input-fingerprint.sh",
        "scripts/check-native-artifact-manifest.sh",
        "scripts/test-native-artifact-manifest.sh",
        "scripts/check-native.sh",
        "scripts/update-checksums.sh",
        "scripts/local_sync_timeout_retry.py",
        "scripts/local_sync_delay_proxy.py",
        "scripts/local_sync_timeout_acceptance.exs",
        "scripts/cloud_sync_acceptance.exs",
        "scripts/cloud_sync_acceptance.sh",
        "scripts/local_sync_auth_proxy.py",
        "scripts/local_sync_auth_recovery.py",
        "scripts/local_sync_auth_recovery_acceptance.exs",
        "scripts/local_sync_offline_acceptance.py",
        "scripts/local_sync_offline_acceptance.exs"
      ]
    ]
  end
end
