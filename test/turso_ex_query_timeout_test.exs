defmodule TursoEx.QueryTimeoutTest do
  use ExUnit.Case, async: false

  test "an interrupted SQL statement returns timeout and the connection can run the next query" do
    path = temp_path("query_timeout")
    {:ok, pool} = TursoEx.start_link(database: path, pool_size: 1)
    Process.unlink(pool)

    on_exit(fn ->
      if Process.alive?(pool), do: Supervisor.stop(pool)
      cleanup(path)
    end)

    recursive_sum = """
    WITH RECURSIVE counter(n) AS (
      VALUES (0)
      UNION ALL
      SELECT n + 1 FROM counter WHERE n < 5000000
    )
    SELECT sum(n) FROM counter
    """

    started_at = System.monotonic_time(:millisecond)

    assert {:error, %TursoEx.Error{code: :timeout}} =
             TursoEx.query(pool, recursive_sum, [], timeout: 100)

    elapsed_ms = System.monotonic_time(:millisecond) - started_at

    assert elapsed_ms < 1_000

    assert {:ok, %TursoEx.Result{rows: [[42]]}} =
             TursoEx.query(pool, "SELECT 42", [], timeout: 1_000)
  end

  test "busy_timeout is applied per connection while caller timeout interrupts lock waiting" do
    path = temp_path("busy_timeout")
    {:ok, holder} = TursoEx.start_link(database: path, pool_size: 1, busy_timeout: 5_000)
    {:ok, waiter} = TursoEx.start_link(database: path, pool_size: 1, busy_timeout: 5_000)
    Process.unlink(holder)
    Process.unlink(waiter)

    on_exit(fn ->
      if Process.alive?(holder), do: Supervisor.stop(holder)
      if Process.alive?(waiter), do: Supervisor.stop(waiter)
      cleanup(path)
    end)

    assert {:ok, _} = TursoEx.execute(holder, "CREATE TABLE busy_rows (value TEXT NOT NULL)")

    assert {:error, :rollback_lock_test} =
             DBConnection.transaction(holder, fn connection ->
               assert {:ok, _} =
                        TursoEx.execute(connection, "INSERT INTO busy_rows VALUES ('held')")

               result =
                 Task.async(fn ->
                   TursoEx.execute(waiter, "INSERT INTO busy_rows VALUES ('waited')", [],
                     timeout: 100
                   )
                 end)
                 |> Task.await(1_000)

               send(self(), {:busy_query_result, result})
               DBConnection.rollback(connection, :rollback_lock_test)
             end)

    assert_receive {:busy_query_result, {:error, %TursoEx.Error{code: :timeout}}}, 1_000

    assert {:ok, %TursoEx.Result{rows: [[0]]}} =
             TursoEx.query(waiter, "SELECT COUNT(*) FROM busy_rows")

    assert {:ok, %TursoEx.Result{num_rows: 1}} =
             TursoEx.execute(waiter, "INSERT INTO busy_rows VALUES ('recovered')")
  end

  test "a timed-out statement rolls back transaction work before the next query" do
    path = temp_path("transaction_timeout")
    {:ok, pool} = TursoEx.start_link(database: path, pool_size: 1)
    Process.unlink(pool)

    on_exit(fn ->
      if Process.alive?(pool), do: Supervisor.stop(pool)
      cleanup(path)
    end)

    assert {:ok, _} = TursoEx.execute(pool, "CREATE TABLE timeout_rows (value TEXT NOT NULL)")

    recursive_sum = """
    WITH RECURSIVE counter(n) AS (
      VALUES (0)
      UNION ALL
      SELECT n + 1 FROM counter WHERE n < 5000000
    )
    SELECT sum(n) FROM counter
    """

    transaction_result =
      DBConnection.transaction(pool, fn connection ->
        assert {:ok, _} =
                 TursoEx.execute(connection, "INSERT INTO timeout_rows(value) VALUES ('pending')")

        assert {:error, %TursoEx.Error{code: :timeout}} =
                 TursoEx.query(connection, recursive_sum, [], timeout: 100)

        :completed_after_timeout
      end)

    assert match?({:error, _}, transaction_result)

    assert {:ok, %TursoEx.Result{rows: [[0]]}} =
             TursoEx.query(pool, "SELECT COUNT(*) FROM timeout_rows")

    assert {:ok, %TursoEx.Result{rows: [[42]]}} =
             TursoEx.query(pool, "SELECT 42", [], timeout: 1_000)
  end

  test "closing a connection cancels and releases an open cursor" do
    path = temp_path("close_cursor")
    assert {:ok, database} = TursoEx.Native.open_local(path)
    assert {:ok, connection} = TursoEx.Native.connect(database)

    assert {:ok, 0} =
             TursoEx.Native.execute(connection, "CREATE TABLE cursor_rows (value INTEGER)", [])

    assert {:ok, {cursor, ["value"]}} =
             TursoEx.Native.open_cursor(
               connection,
               "SELECT value FROM cursor_rows",
               [],
               5_000,
               73_091
             )

    started_at = System.monotonic_time(:millisecond)
    assert :ok = TursoEx.Native.close_connection(connection)
    assert System.monotonic_time(:millisecond) - started_at < 1_000
    assert {:ok, {[], true}} = TursoEx.Native.fetch_cursor(cursor, 10, 1_024)
    assert :ok = TursoEx.Native.close_database(database)
    cleanup(path)
  end

  defp temp_path(prefix),
    do:
      Path.join(System.tmp_dir!(), "turso_ex_#{prefix}_#{System.unique_integer([:positive])}.db")

  defp cleanup(path) do
    Enum.each([path, path <> "-wal", path <> "-shm"], &File.rm/1)
  end
end
