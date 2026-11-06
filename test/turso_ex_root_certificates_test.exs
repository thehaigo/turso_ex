defmodule TursoEx.RootCertificatesTest do
  use ExUnit.Case, async: false

  alias TursoEx.DatabaseOwner
  alias TursoEx.RootCertificates

  @mobile_target Mix.target() in [:ios, :android]

  setup do
    previous = System.get_env("SSL_CERT_FILE")
    System.delete_env("SSL_CERT_FILE")

    on_exit(fn ->
      if is_nil(previous),
        do: System.delete_env("SSL_CERT_FILE"),
        else: System.put_env("SSL_CERT_FILE", previous)
    end)

    :ok
  end

  test "mobile sync returns the packaged public roots without mutating the environment" do
    if @mobile_target do
      assert {:ok, pem} = RootCertificates.prepare_for_sync()
      assert byte_size(pem) > 100_000
      assert System.get_env("SSL_CERT_FILE") == nil
    else
      assert {:ok, nil} = RootCertificates.prepare_for_sync()
      assert System.get_env("SSL_CERT_FILE") == nil
    end
  end

  test "an explicit CA file is returned as PEM without changing its environment setting" do
    path = Path.join(List.to_string(:code.priv_dir(:turso_ex)), "native/cacert.pem")
    pem = File.read!(path)
    System.put_env("SSL_CERT_FILE", path)

    assert {:ok, ^pem} = RootCertificates.prepare_for_sync()
    assert System.get_env("SSL_CERT_FILE") == path
  end

  test "an invalid explicit CA path returns a clear error before native sync open" do
    database = temp_path("missing_ca")
    missing_ca_file = temp_path("missing_ca_file")
    key = TursoEx.database_key(database: database, remote_url: "http://127.0.0.1:9")
    opts = [database: database, remote_url: "http://127.0.0.1:9", sync_enabled: true]
    System.put_env("SSL_CERT_FILE", missing_ca_file)

    assert {:ok, _started} = Application.ensure_all_started(:turso_ex)

    assert {:error, %TursoEx.Error{message: message}} = DatabaseOwner.acquire(key, opts)
    assert message =~ "SSL_CERT_FILE"
    refute Map.has_key?(:sys.get_state(DatabaseOwner).entries, key)
    refute File.exists?(database)
  end

  test "a malformed explicit CA file is rejected before native sync open" do
    path = temp_path("malformed_ca")
    File.write!(path, "not a PEM certificate")
    on_exit(fn -> File.rm(path) end)
    System.put_env("SSL_CERT_FILE", path)

    assert {:error, {:error, message}} = RootCertificates.prepare_for_sync()
    assert message =~ "PEM-encoded X.509 certificate"
    assert System.get_env("SSL_CERT_FILE") == path
  end

  defp temp_path(prefix),
    do: Path.join(System.tmp_dir!(), "turso_ex_#{prefix}_#{System.unique_integer([:positive])}")
end
