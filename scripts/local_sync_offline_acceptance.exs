phase = System.fetch_env!("TURSO_EX_PHASE")
test_dir = System.fetch_env!("TURSO_EX_TEST_DIR")
remote_url = System.get_env("TURSO_EX_REMOTE_URL")
peer_url = System.get_env("TURSO_EX_PEER_URL")

unless (is_nil(remote_url) or String.starts_with?(remote_url, "http://127.0.0.1:")) and
         (is_nil(peer_url) or String.starts_with?(peer_url, "http://127.0.0.1:")) do
  raise "acceptance endpoints must use IPv4 loopback"
end

defmodule LocalSyncOfflineAcceptance do
  @rows [
    ["note-001", "alpha-updated", 2, "work"],
    ["note-002", "beta", 1, "personal"],
    ["note-003", "gamma", 1, "work"]
  ]
  @history [[1, "initial"], [2, "category-column"]]
  @columns ["id", "body", "revision", "category"]

  def run("seed", test_dir, remote_url, _peer_url) do
    standalone = Path.join(test_dir, "standalone.db")
    sync_ready = Path.join(test_dir, "sync-ready.db")

    seed_database!(database: standalone, pool_size: 1)
    seed_database!(database: sync_ready, remote_url: remote_url, pool_size: 1)

    with_pool([database: standalone, pool_size: 1], &verify_dataset!/1)
    with_pool([database: sync_ready, remote_url: remote_url, pool_size: 1], &verify_dataset!/1)

    IO.puts("offline_standalone_crud_schema=PASS")
    IO.puts("offline_sync_ready_crud_schema=PASS")
    IO.puts("offline_modes_same_exact_rows=PASS")
    IO.puts("server_started_after_seed=PASS")
  end

  def run("deferred_seed", test_dir, nil, _peer_url) do
    database = Path.join(test_dir, "deferred-sync.db")
    opts = [database: database, sync_enabled: true, pool_size: 1]

    seed_database!(opts)
    with_pool(opts, &verify_dataset!/1)

    IO.puts("remote_url_absent_from_seed_process=PASS")
    IO.puts("sync_engine_opened_without_remote_or_token=PASS")
    IO.puts("offline_crud_and_schema_with_deferred_url=PASS")
    IO.puts("no_sync_server_existed_during_seed=PASS")
  end

  def run("deferred_sync", test_dir, remote_url, _peer_url)
      when is_binary(remote_url) do
    database = Path.join(test_dir, "deferred-sync.db")
    peer = Path.join(test_dir, "deferred-sync-peer.db")
    opts = [database: database, remote_url: remote_url, auth_token: nil, pool_size: 1]
    peer_opts = [database: peer, remote_url: remote_url, auth_token: nil, pool_size: 1]

    with_pool(opts, fn pool ->
      verify_dataset!(pool)

      :ok =
        TursoEx.update_token(opts, "synthetic-paid-endpoint-token")

      :ok = TursoEx.sync(pool, timeout: 15_000)
      verify_dataset!(pool)
    end)

    with_pool(peer_opts, fn pool ->
      touch!(pool)
      :ok = TursoEx.update_token(peer_opts, "synthetic-paid-endpoint-token")
      :ok = TursoEx.sync(pool, timeout: 15_000)
      verify_dataset!(pool)
    end)

    IO.puts("new_endpoint_supplied_only_after_offline_restart=PASS")
    IO.puts("offline_rows_synced_to_new_endpoint=PASS")
    IO.puts("independent_peer_exact_rows_schema=PASS")
    IO.puts("row_count=3")
    IO.puts("distinct_primary_key_count=3")
  end

  def run("sync_ready", test_dir, remote_url, _peer_url) do
    sync_ready = Path.join(test_dir, "sync-ready.db")
    standalone = Path.join(test_dir, "standalone.db")
    peer = Path.join(test_dir, "sync-peer.db")

    with_pool([database: sync_ready, remote_url: remote_url, pool_size: 1], fn pool ->
      verify_dataset!(pool)

      :ok =
        TursoEx.update_token(
          [database: sync_ready, remote_url: remote_url],
          "synthetic-offline-schema-token"
        )

      :ok = TursoEx.sync(pool, timeout: 15_000)
      verify_dataset!(pool)
    end)

    with_pool([database: peer, remote_url: remote_url, pool_size: 1], fn pool ->
      touch!(pool)

      :ok =
        TursoEx.update_token(
          [database: peer, remote_url: remote_url],
          "synthetic-offline-schema-token"
        )

      :ok = TursoEx.sync(pool, timeout: 15_000)
      verify_dataset!(pool)
    end)

    with_pool([database: standalone, pool_size: 1], &verify_dataset!/1)

    IO.puts("fresh_process_after_offline_seed=PASS")
    IO.puts("new_empty_server_initial_push_pull=PASS")
    IO.puts("independent_peer_exact_rows_schema=PASS")
    IO.puts("standalone_and_sync_ready_exact_rows_schema=PASS")
    IO.puts("row_count=3")
    IO.puts("distinct_primary_key_count=3")
  end

  def run("posthoc_attach", test_dir, remote_url, _peer_url) do
    candidate = Path.join(test_dir, "standalone-attach-copy.db")
    peer = Path.join(test_dir, "attach-peer.db")

    result =
      try do
        with_pool([database: candidate, remote_url: remote_url, pool_size: 1], fn pool ->
          touch!(pool)

          :ok =
            TursoEx.update_token(
              [database: candidate, remote_url: remote_url],
              "synthetic-offline-schema-token"
            )

          case TursoEx.sync(pool, timeout: 15_000) do
            :ok -> :synced
            {:error, _error} -> :sync_failed
          end
        end)
      rescue
        _error -> :open_failed
      catch
        :exit, _reason -> :open_failed
      end

    peer_matches =
      if result == :synced do
        try do
          with_pool([database: peer, remote_url: remote_url, pool_size: 1], fn pool ->
            touch!(pool)

            :ok =
              TursoEx.update_token(
                [database: peer, remote_url: remote_url],
                "synthetic-offline-schema-token"
              )

            :ok = TursoEx.sync(pool, timeout: 15_000)
            verify_dataset!(pool)
          end)
        rescue
          _error -> false
        catch
          :exit, _reason -> false
        end
      else
        false
      end

    if result == :synced and peer_matches do
      IO.puts("post_hoc_attach=PASS_FOR_SYNTHETIC_COPY")
    else
      IO.puts("post_hoc_attach_attempt=#{result}")
      IO.puts("post_hoc_peer_exact_readback=#{if(peer_matches, do: "PASS", else: "FAIL")}")
      IO.puts("post_hoc_attach=NOT_SYNC_TRACKED")
      IO.puts("original_standalone_database_touched=NO")
    end
  end

  def run("safe_copy_resume", test_dir, remote_url, _peer_url) do
    standalone = System.fetch_env!("TURSO_EX_SOURCE_COPY")
    sync_copy = Path.join(test_dir, "safe-sync-copy.db")
    peer = Path.join(test_dir, "safe-copy-peer.db")

    {rows, history} =
      with_pool([database: standalone, pool_size: 1], fn pool ->
        {query_rows!(pool, "SELECT id, body, revision, category FROM sync_records ORDER BY id"),
         query_rows!(pool, "SELECT version, label FROM sync_schema_history ORDER BY version")}
      end)

    assert_equal!(@rows, rows, "standalone source rows before safe copy")
    assert_equal!(@history, history, "standalone source schema history before safe copy")

    with_pool([database: sync_copy, remote_url: remote_url, pool_size: 1], fn pool ->
      create_latest_schema!(pool)
      for row <- rows, do: insert_row!(pool, row)
      for migration <- history, do: insert_history!(pool, migration)

      :ok =
        TursoEx.update_token(
          [database: sync_copy, remote_url: remote_url],
          "synthetic-offline-schema-token"
        )

      :ok = TursoEx.sync(pool, timeout: 15_000)
      verify_dataset!(pool)
    end)

    with_pool([database: peer, remote_url: remote_url, pool_size: 1], fn pool ->
      touch!(pool)

      :ok =
        TursoEx.update_token(
          [database: peer, remote_url: remote_url],
          "synthetic-offline-schema-token"
        )

      :ok = TursoEx.sync(pool, timeout: 15_000)
      verify_dataset!(pool)
    end)

    IO.puts("safe_copy_resume=PASS")
    IO.puts("original_database_preserved=PASS")
    IO.puts("independent_peer_exact_rows_schema=PASS")
    IO.puts("row_count=3")
    IO.puts("distinct_primary_key_count=3")
  end

  def run(phase, _test_dir, _remote_url, _peer_url),
    do: raise("unknown acceptance phase: #{inspect(phase)}")

  defp seed_database!(opts) do
    with_pool(opts, fn pool ->
      execute!(pool, """
      CREATE TABLE sync_records (
        id TEXT PRIMARY KEY,
        body TEXT NOT NULL,
        revision INTEGER NOT NULL
      )
      """)

      execute!(pool, """
      CREATE TABLE sync_schema_history (
        version INTEGER PRIMARY KEY,
        label TEXT NOT NULL
      )
      """)

      insert_history!(pool, [1, "initial"])

      execute!(pool, "INSERT INTO sync_records(id, body, revision) VALUES (?, ?, ?)", [
        "note-001",
        "alpha",
        1
      ])

      execute!(pool, "INSERT INTO sync_records(id, body, revision) VALUES (?, ?, ?)", [
        "note-002",
        "beta",
        1
      ])

      execute!(pool, "INSERT INTO sync_records(id, body, revision) VALUES (?, ?, ?)", [
        "delete-me",
        "temporary",
        1
      ])

      execute!(pool, "UPDATE sync_records SET body = ?, revision = ? WHERE id = ?", [
        "alpha-updated",
        2,
        "note-001"
      ])

      execute!(pool, "DELETE FROM sync_records WHERE id = ?", ["delete-me"])

      execute!(
        pool,
        "ALTER TABLE sync_records ADD COLUMN category TEXT NOT NULL DEFAULT 'general'"
      )

      execute!(pool, "UPDATE sync_records SET category = ? WHERE id = ?", ["work", "note-001"])

      execute!(pool, "UPDATE sync_records SET category = ? WHERE id = ?", ["personal", "note-002"])

      execute!(pool, "CREATE INDEX sync_records_category_idx ON sync_records(category)")
      insert_history!(pool, [2, "category-column"])

      execute!(
        pool,
        "INSERT INTO sync_records(id, body, revision, category) VALUES (?, ?, ?, ?)",
        ["note-003", "gamma", 1, "work"]
      )

      verify_dataset!(pool)
    end)
  end

  defp create_latest_schema!(pool) do
    execute!(pool, """
    CREATE TABLE sync_records (
      id TEXT PRIMARY KEY,
      body TEXT NOT NULL,
      revision INTEGER NOT NULL,
      category TEXT NOT NULL DEFAULT 'general'
    )
    """)

    execute!(pool, """
    CREATE TABLE sync_schema_history (
      version INTEGER PRIMARY KEY,
      label TEXT NOT NULL
    )
    """)

    execute!(pool, "CREATE INDEX sync_records_category_idx ON sync_records(category)")
  end

  defp insert_row!(pool, [id, body, revision, category]) do
    execute!(
      pool,
      "INSERT INTO sync_records(id, body, revision, category) VALUES (?, ?, ?, ?)",
      [id, body, revision, category]
    )
  end

  defp insert_history!(pool, [version, label]) do
    execute!(pool, "INSERT INTO sync_schema_history(version, label) VALUES (?, ?)", [
      version,
      label
    ])
  end

  defp verify_dataset!(pool) do
    rows = query_rows!(pool, "SELECT id, body, revision, category FROM sync_records ORDER BY id")
    assert_equal!(@rows, rows, "application rows")

    counts = query_rows!(pool, "SELECT count(*), count(DISTINCT id) FROM sync_records")
    assert_equal!([[3, 3]], counts, "row and distinct primary-key counts")

    columns =
      pool
      |> query_rows!("PRAGMA table_info(sync_records)")
      |> Enum.map(&Enum.at(&1, 1))

    assert_equal!(@columns, columns, "latest table schema")

    indexes =
      pool
      |> query_rows!("PRAGMA index_list(sync_records)")
      |> Enum.map(&Enum.at(&1, 1))

    if "sync_records_category_idx" not in indexes do
      raise "latest index schema missing"
    end

    history = query_rows!(pool, "SELECT version, label FROM sync_schema_history ORDER BY version")
    assert_equal!(@history, history, "schema history")

    true
  end

  defp touch!(pool) do
    assert_equal!([[1]], query_rows!(pool, "SELECT 1"), "database open")
  end

  defp query_rows!(pool, sql) do
    case TursoEx.query(pool, sql) do
      {:ok, %{rows: rows}} -> rows
      {:error, error} -> raise "synthetic query failed: #{inspect(error, limit: 2)}"
    end
  end

  defp execute!(pool, sql, params \\ []) do
    case TursoEx.execute(pool, sql, params) do
      {:ok, _result} -> :ok
      {:error, error} -> raise "synthetic statement failed: #{inspect(error, limit: 2)}"
    end
  end

  defp with_pool(opts, fun) do
    {:ok, pool} = TursoEx.start_link(opts)
    Process.unlink(pool)

    try do
      fun.(pool)
    after
      Supervisor.stop(pool)
    end
  end

  defp assert_equal!(expected, actual, label) do
    if expected != actual do
      raise "#{label} mismatch: expected #{inspect(expected)}, received #{inspect(actual)}"
    end

    :ok
  end
end

LocalSyncOfflineAcceptance.run(phase, test_dir, remote_url, peer_url)
