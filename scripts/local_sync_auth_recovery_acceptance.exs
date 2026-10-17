test_dir = System.fetch_env!("TURSO_EX_TEST_DIR")
proxy_url = System.fetch_env!("TURSO_EX_AUTH_PROXY_URL")

unless String.starts_with?(proxy_url, "http://127.0.0.1:") do
  raise "acceptance endpoint must bind to IPv4 loopback"
end

valid_token = "synthetic-local-auth-recovery-token"
invalid_token = "synthetic-local-auth-recovery-invalid-token"

client_opts = [
  database: Path.join(test_dir, "auth-recovery-client.db"),
  remote_url: proxy_url,
  auth_token: nil,
  pool_size: 1
]

{:ok, client} = TursoEx.start_link(client_opts)
Process.unlink(client)

try do
  {:ok, _} =
    TursoEx.execute(
      client,
      "CREATE TABLE auth_recovery_notes (id TEXT PRIMARY KEY, body TEXT NOT NULL)"
    )

  {:ok, %{num_rows: 1}} =
    TursoEx.execute(
      client,
      "INSERT INTO auth_recovery_notes(id, body) VALUES (?, ?)",
      ["auth-recovery-row-01", "synthetic offline row"]
    )

  IO.puts("offline_local_write_before_auth=PASS")
  :ok = TursoEx.update_token(client_opts, invalid_token)

  case TursoEx.sync(client) do
    {:error, _error} -> IO.puts("synthetic_auth_rejection=PASS")
    _other -> raise "expected loopback auth rejection; no error details were emitted"
  end

  :ok = TursoEx.update_token(client_opts, valid_token)
  :ok = TursoEx.sync(client, timeout: 10_000)
  IO.puts("token_update_and_retry=PASS")

  verifier_opts = [
    database: Path.join(test_dir, "auth-recovery-verifier.db"),
    remote_url: proxy_url,
    auth_token: valid_token,
    pool_size: 1
  ]

  {:ok, verifier} = TursoEx.start_link(verifier_opts)
  Process.unlink(verifier)

  try do
    :ok = TursoEx.sync(verifier, timeout: 10_000)

    {:ok, %{rows: [["auth-recovery-row-01", "synthetic offline row"]]}} =
      TursoEx.query(
        verifier,
        "SELECT id, body FROM auth_recovery_notes ORDER BY id"
      )

    {:ok, %{rows: [[1, 1]]}} =
      TursoEx.query(
        verifier,
        "SELECT count(*), count(DISTINCT id) FROM auth_recovery_notes"
      )

    IO.puts("independent_database_pull_readback=PASS")
    IO.puts("row_count=1")
    IO.puts("distinct_primary_key_count=1")
  after
    Supervisor.stop(verifier)
  end
after
  Supervisor.stop(client)
end
