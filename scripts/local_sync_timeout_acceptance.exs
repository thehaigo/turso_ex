test_dir = System.fetch_env!("TURSO_EX_TEST_DIR")
proxy_url = System.fetch_env!("TURSO_EX_PROXY_URL")
server_url = System.fetch_env!("TURSO_EX_SERVER_URL")
delay_ms = String.to_integer(System.fetch_env!("TURSO_EX_DELAY_MS"))

unless String.starts_with?(proxy_url, "http://127.0.0.1:") and
         String.starts_with?(server_url, "http://127.0.0.1:") do
  raise "acceptance targets must bind to IPv4 loopback"
end

client_opts = [
  database: Path.join(test_dir, "client-a.db"),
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
      "CREATE TABLE sync_timeout_notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)"
    )

  {:ok, %{num_rows: 1}} =
    TursoEx.execute(client, "INSERT INTO sync_timeout_notes(id, body) VALUES (?, ?)", [
      101,
      "synthetic-timeout-retry-a"
    ])

  {:ok, %{num_rows: 1}} =
    TursoEx.execute(client, "INSERT INTO sync_timeout_notes(id, body) VALUES (?, ?)", [
      102,
      "synthetic-timeout-retry-b"
    ])

  IO.puts("offline_local_write_before_first_sync=PASS")
  :ok = TursoEx.update_token(client_opts, "synthetic-loopback-acceptance-token")

  case TursoEx.sync(client, sync_timeout: 250, timeout: 5_000) do
    {:error, %TursoEx.Error{code: :timeout}} ->
      IO.puts("rust_deadline_and_future_cancellation=PASS")

    other ->
      raise "expected Rust-side sync timeout before caller timeout, got #{inspect(other)}"
  end

  Process.sleep(delay_ms + 300)
  :ok = TursoEx.sync(client, timeout: 5_000)
  IO.puts("same_pool_retry_after_timeout=PASS")

  peer_opts = [
    database: Path.join(test_dir, "client-b.db"),
    remote_url: server_url,
    auth_token: nil,
    pool_size: 1
  ]

  {:ok, peer} = TursoEx.start_link(peer_opts)
  Process.unlink(peer)
  :ok = TursoEx.update_token(peer_opts, "synthetic-loopback-peer-token")

  try do
    :ok = TursoEx.sync(peer, timeout: 5_000)

    {:ok, %{rows: [[2, 2]]}} =
      TursoEx.query(
        peer,
        "SELECT count(*), count(DISTINCT id) FROM sync_timeout_notes"
      )

    {:ok, %{rows: [["synthetic-timeout-retry-a"], ["synthetic-timeout-retry-b"]]}} =
      TursoEx.query(peer, "SELECT body FROM sync_timeout_notes ORDER BY id")

    IO.puts("retry_data_row_count=2")
    IO.puts("retry_distinct_primary_key_count=2")
    IO.puts("peer_pull_after_retry=PASS")
  after
    Supervisor.stop(peer)
  end
after
  Supervisor.stop(client)
end
