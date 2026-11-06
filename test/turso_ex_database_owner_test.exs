defmodule TursoEx.DatabaseOwnerTest do
  use ExUnit.Case, async: false

  alias TursoEx.DatabaseOwner
  alias TursoEx.Native

  test "relative, absolute, and symlink paths share one owner with reference-counted close" do
    root = temp_path("owner_paths")
    real_dir = Path.join([root, "real", "nested"])
    alias_dir = Path.join(root, "alias")
    File.mkdir_p!(real_dir)
    File.ln_s!(real_dir, alias_dir)
    database = Path.join(real_dir, "shared.db")
    relative_database = Path.relative_to(database, File.cwd!())
    key = TursoEx.database_key(database: relative_database)
    assert key == TursoEx.database_key(database: database)
    assert key == TursoEx.database_key(database: Path.join(alias_dir, "shared.db"))

    assert TursoEx.database_key(database: Path.join(alias_dir, "../sibling.db")) ==
             TursoEx.database_key(database: Path.join(Path.dirname(real_dir), "sibling.db"))

    refute TursoEx.database_key(database: Path.join(alias_dir, "../sibling.db")) ==
             TursoEx.database_key(database: Path.join(root, "sibling.db"))

    on_exit(fn -> File.rm_rf(root) end)

    pool1 = start_pool(database: relative_database, pool_size: 1)
    on_exit(fn -> stop_pool(pool1) end)
    pool2 = start_pool(database: Path.join(alias_dir, "shared.db"), pool_size: 1)
    on_exit(fn -> stop_pool(pool2) end)

    assert {:ok, _} = TursoEx.execute(pool1, "CREATE TABLE owner_shared (value TEXT NOT NULL)")

    assert {:ok, %TursoEx.Result{num_rows: 1}} =
             TursoEx.execute(pool1, "INSERT INTO owner_shared VALUES (?)", ["synthetic"])

    assert {:ok, %TursoEx.Result{rows: [["synthetic"]]}} =
             TursoEx.query(pool2, "SELECT value FROM owner_shared")

    state = :sys.get_state(DatabaseOwner)
    assert Map.keys(state.entries) == [key]
    assert MapSet.size(state.entries[key].pids) == 2

    stop_pool(pool1)
    assert MapSet.size(:sys.get_state(DatabaseOwner).entries[key].pids) == 1

    stop_pool(pool2)
    refute Map.has_key?(:sys.get_state(DatabaseOwner).entries, key)

    reopened = start_pool(database: database, pool_size: 1)
    on_exit(fn -> stop_pool(reopened) end)

    assert {:ok, %TursoEx.Result{rows: [["synthetic"]]}} =
             TursoEx.query(reopened, "SELECT value FROM owner_shared")
  end

  test "native open uses the canonical path captured before a symlink is retargeted" do
    root = temp_path("owner_symlink_retarget")
    first_dir = Path.join(root, "first")
    second_dir = Path.join(root, "second")
    alias_dir = Path.join(root, "active")
    File.mkdir_p!(first_dir)
    File.mkdir_p!(second_dir)
    File.ln_s!(first_dir, alias_dir)
    opts = [database: Path.join(alias_dir, "records.db")]
    first_path = TursoEx.database_key(database: Path.join(first_dir, "records.db"))
    second_path = Path.join(second_dir, "records.db")
    key = TursoEx.database_key(opts)
    assert key == first_path

    File.rm!(alias_dir)
    File.ln_s!(second_dir, alias_dir)
    on_exit(fn -> File.rm_rf(root) end)
    assert {:ok, _} = Application.ensure_all_started(:turso_ex)

    assert {:ok, database} = DatabaseOwner.acquire(key, opts)

    try do
      assert {:ok, connection} = Native.connect(database)

      try do
        assert {:ok, _} =
                 Native.execute(connection, "CREATE TABLE canonical_marker (value TEXT)", [])

        assert {:ok, _} =
                 Native.execute(connection, "INSERT INTO canonical_marker VALUES (?)", [
                   "first-target"
                 ])
      after
        Native.close_connection(connection)
      end
    after
      assert :ok = DatabaseOwner.release(key)
    end

    sync_opts = Keyword.put(opts, :remote_url, "http://127.0.0.1:9")
    assert {:ok, sync_database} = DatabaseOwner.acquire(key, sync_opts)

    try do
      assert {:ok, connection} = Native.connect(sync_database)

      try do
        assert {:ok, {_columns, [["first-target"]]}} =
                 Native.query_rows(connection, "SELECT value FROM canonical_marker", [])
      after
        Native.close_connection(connection)
      end
    after
      assert :ok = DatabaseOwner.release(key)
    end

    assert native_marker_count(first_path) == 1
    assert native_marker_count(second_path) == 0
  end

  test "in-memory sentinels stay in-memory native paths" do
    for database <- [:memory, ":memory:"] do
      pool = start_pool(database: database, pool_size: 1)
      on_exit(fn -> stop_pool(pool) end)

      assert {:ok, _} = TursoEx.execute(pool, "CREATE TABLE memory_marker (value TEXT)")

      assert {:ok, %TursoEx.Result{num_rows: 1}} =
               TursoEx.execute(pool, "INSERT INTO memory_marker VALUES (?)", ["isolated"])

      assert {:ok, %TursoEx.Result{rows: [["isolated"]]}} =
               TursoEx.query(pool, "SELECT value FROM memory_marker")

      stop_pool(pool)
    end

    deferred_memory_opts = [database: :memory, sync_enabled: true, pool_size: 1]
    assert {:ok, _} = Application.ensure_all_started(:turso_ex)

    assert {:error, %TursoEx.Error{message: message}} =
             DatabaseOwner.acquire(
               TursoEx.database_key(deferred_memory_opts),
               deferred_memory_opts
             )

    assert message =~ "deferred remote_url requires a file-backed database"
  end

  test "one file rejects concurrent local/sync and different remote configurations" do
    database = temp_path("owner_modes")
    local_opts = [database: database, pool_size: 1]

    sync_opts = [
      database: database,
      remote_url: "http://127.0.0.1:9",
      auth_token: nil,
      pool_size: 1
    ]

    other_sync_opts = [
      database: database,
      remote_url: "http://127.0.0.1:10",
      auth_token: nil,
      pool_size: 1
    ]

    key = TursoEx.database_key(local_opts)
    on_exit(fn -> cleanup_database(database) end)

    local_pool = start_pool(local_opts)
    on_exit(fn -> stop_pool(local_pool) end)
    assert {:ok, _} = TursoEx.execute(local_pool, "CREATE TABLE explicit_handoff (value TEXT)")

    assert {:error, _} = start_pool_result(sync_opts)
    assert MapSet.size(:sys.get_state(DatabaseOwner).entries[key].pids) == 1

    stop_pool(local_pool)
    refute Map.has_key?(:sys.get_state(DatabaseOwner).entries, key)

    sync_pool = start_pool(sync_opts)
    on_exit(fn -> stop_pool(sync_pool) end)
    assert {:error, _} = start_pool_result(other_sync_opts)
    assert :ok = TursoEx.update_token(sync_opts, "synthetic-owner-token")
    assert {:error, %TursoEx.Error{}} = TursoEx.update_token(local_opts, "wrong-mode-token")
    assert {:error, %TursoEx.Error{}} = TursoEx.update_token(other_sync_opts, "wrong-url-token")

    stop_pool(sync_pool)
    refute Map.has_key?(:sys.get_state(DatabaseOwner).entries, key)

    # A sync-managed path remains protected from local-only reopen in this BEAM,
    # including after all pools have released their handles.
    assert {:error, _} = start_pool_result(local_opts)
    refute Map.has_key?(:sys.get_state(DatabaseOwner).entries, key)

    reopened_sync = start_pool(sync_opts)
    on_exit(fn -> stop_pool(reopened_sync) end)
    assert :ok = TursoEx.update_token(sync_opts, "synthetic-owner-token-2")
    stop_pool(reopened_sync)

    # Endpoint changes are allowed only after all handles close. This does not
    # switch accounts or migrate/segregate the rows in the local database.
    other_endpoint_pool = start_pool(other_sync_opts)
    on_exit(fn -> stop_pool(other_endpoint_pool) end)
    assert {:error, %TursoEx.Error{}} = TursoEx.update_token(sync_opts, "stale-endpoint-token")
    assert :ok = TursoEx.update_token(other_sync_opts, "synthetic-other-endpoint-token")
    stop_pool(other_endpoint_pool)

    assert {:error, _} = start_pool_result(local_opts)

    reopened_sync = start_pool(sync_opts)
    on_exit(fn -> stop_pool(reopened_sync) end)
    assert :ok = TursoEx.update_token(sync_opts, "synthetic-owner-token-3")
  end

  test "sync-enabled offline file can receive its first remote URL after restart" do
    database = temp_path("owner_deferred_remote")
    deferred_opts = [database: database, sync_enabled: true, pool_size: 1]

    first_remote_opts =
      Keyword.merge(deferred_opts,
        remote_url: "http://127.0.0.1:9",
        auth_token: nil,
        sync_enabled: true
      )

    second_remote_opts =
      Keyword.put(first_remote_opts, :remote_url, "http://127.0.0.1:10")

    on_exit(fn -> cleanup_database(database) end)

    offline_pool = start_pool(deferred_opts)
    on_exit(fn -> stop_pool(offline_pool) end)

    assert {:ok, _} =
             TursoEx.execute(offline_pool, "CREATE TABLE deferred_remote (id TEXT PRIMARY KEY)")

    assert {:ok, %TursoEx.Result{num_rows: 1}} =
             TursoEx.execute(offline_pool, "INSERT INTO deferred_remote VALUES (?)", [
               "offline-row"
             ])

    assert {:error, %TursoEx.Error{message: message}} =
             TursoEx.update_token(deferred_opts, "synthetic-before-endpoint-token")

    assert message =~ "remote_url is not configured"
    stop_pool(offline_pool)

    linked_pool = start_pool(first_remote_opts)

    assert {:ok, %TursoEx.Result{rows: [["offline-row"]]}} =
             TursoEx.query(linked_pool, "SELECT id FROM deferred_remote")

    assert :ok = TursoEx.update_token(first_remote_opts, "synthetic-after-endpoint-token")
    stop_pool(linked_pool)

    retargeted_pool = start_pool(second_remote_opts)

    assert {:ok, %TursoEx.Result{rows: [["offline-row"]]}} =
             TursoEx.query(retargeted_pool, "SELECT id FROM deferred_remote")

    assert :ok = TursoEx.update_token(second_remote_opts, "synthetic-new-endpoint-token")
    stop_pool(retargeted_pool)
  end

  test "parallel opens of one path with different modes allow exactly one configuration" do
    database = temp_path("owner_parallel")
    key = TursoEx.database_key(database: database)
    on_exit(fn -> cleanup_database(database) end)

    results =
      [
        [database: database, pool_size: 1],
        [database: database, remote_url: "http://127.0.0.1:9", auth_token: nil, pool_size: 1]
      ]
      |> Enum.map(&Task.async(fn -> start_pool_result(&1) end))
      |> Enum.map(&Task.await(&1, 10_000))

    pools = for {:ok, pool} <- results, do: pool
    errors = for {:error, error} <- results, do: error
    assert length(pools) == 1
    assert length(errors) == 1
    Enum.each(pools, &stop_pool/1)
    refute Map.has_key?(:sys.get_state(DatabaseOwner).entries, key)
  end

  test "a failed native open does not leave an owner entry" do
    database = Path.join(temp_path("missing_parent"), "nested/db.sqlite")
    key = TursoEx.database_key(database: database)

    assert {:error, _} = start_pool_result(database: database, pool_size: 1)
    refute Map.has_key?(:sys.get_state(DatabaseOwner).entries, key)
  end

  defp start_pool(opts) do
    {:ok, pool} = start_pool_result(opts)
    pool
  end

  defp start_pool_result(opts) do
    case TursoEx.start_link(opts) do
      {:ok, pool} ->
        Process.unlink(pool)

        case TursoEx.query(pool, "SELECT 1") do
          {:ok, _result} ->
            {:ok, pool}

          {:error, error} ->
            stop_pool(pool)
            {:error, error}
        end

      other ->
        other
    end
  end

  defp stop_pool(pool) when is_pid(pool) do
    if Process.alive?(pool), do: Supervisor.stop(pool)
    :ok
  end

  defp cleanup_database(path) do
    Enum.each(
      [
        path,
        path <> "-wal",
        path <> "-shm",
        path <> "-info",
        path <> "-changes",
        path <> "-wal-revert",
        Path.rootname(path) <> ".db-log"
      ],
      &File.rm/1
    )
  end

  defp native_marker_count(path) do
    assert {:ok, database} = Native.open_local(path)
    assert {:ok, connection} = Native.connect(database)

    try do
      assert {:ok, {_columns, [[count]]}} =
               Native.query_rows(
                 connection,
                 "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'canonical_marker'",
                 []
               )

      count
    after
      Native.close_connection(connection)
      Native.close_database(database)
    end
  end

  defp temp_path(prefix),
    do:
      Path.join(System.tmp_dir!(), "turso_ex_#{prefix}_#{System.unique_integer([:positive])}.db")
end
