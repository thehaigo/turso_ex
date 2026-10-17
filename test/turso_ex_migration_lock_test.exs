defmodule TursoEx.MigrationLockTest do
  use ExUnit.Case, async: false

  test "independent BEAMs serialize migrations and a failed migration releases the OS lock" do
    path = temp_path("migration_lock")

    script =
      Path.join(
        System.tmp_dir!(),
        "turso_ex_migration_worker_#{System.unique_integer([:positive])}.exs"
      )

    File.write!(script, worker_source())
    on_exit(fn -> cleanup(path, script) end)

    args = args_for(script, path, "bootstrap")
    assert {0, output} = run_worker(args)
    assert output =~ "BOOTSTRAP_DONE"

    first = open_worker(args_for(script, path, "run_once"))
    first_output_so_far = await_marker(first, "RUN_ONCE_LOCKED", "")
    second = open_worker(args_for(script, path, "run_once"))

    assert {0, first_output} = await_worker(first, first_output_so_far)
    assert {0, second_output} = await_worker(second, "")
    assert first_output =~ "RUN_ONCE_LOCKED"
    refute second_output =~ "RUN_ONCE_LOCKED"

    assert {0, failure_output} = run_worker(args_for(script, path, "fail_then_recover"))
    assert failure_output =~ "EXPECTED_FAILURE"
    assert failure_output =~ "RECOVERY_MIGRATION_RAN"

    assert {0, restart_output} = run_worker(args_for(script, path, "repeat"))
    assert restart_output =~ "REPEAT_DONE"
    refute restart_output =~ "RECOVERY_MIGRATION_RAN"

    assert {:ok, database} = TursoEx.Native.open_local(path)
    assert {:ok, connection} = TursoEx.Native.connect(database)

    assert {:ok, {_, [[1]]}} =
             TursoEx.Native.query_rows(
               connection,
               "SELECT COUNT(*) FROM run_once_markers",
               []
             )

    assert {:ok, {_, [[1]]}} =
             TursoEx.Native.query_rows(
               connection,
               "SELECT COUNT(*) FROM recovered_markers",
               []
             )

    assert :ok = TursoEx.Native.close_connection(connection)
    assert :ok = TursoEx.Native.close_database(database)
  end

  defp args_for(script, path, mode) do
    code_paths = Path.wildcard("_build/test/lib/*/ebin")
    Enum.flat_map(code_paths, &["-pa", Path.expand(&1)]) ++ [script, path, mode]
  end

  defp open_worker(args) do
    executable = System.find_executable("elixir") || raise "elixir executable not found"

    Port.open(
      {:spawn_executable, executable},
      [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:args, args},
        {:env, [{~c"ERL_FLAGS", ~c"+S 1:1"}, {~c"MIX_ENV", ~c"test"}]}
      ]
    )
  end

  defp run_worker(args) do
    args
    |> open_worker()
    |> await_worker("")
  end

  defp await_marker(port, marker, output) do
    receive do
      {^port, {:data, data}} ->
        output = output <> data
        if String.contains?(output, marker), do: output, else: await_marker(port, marker, output)
    after
      10_000 ->
        Port.close(port)
        flunk("migration worker did not emit #{marker}; output: #{output}")
    end
  end

  defp await_worker(port, output) do
    receive do
      {^port, {:data, data}} -> await_worker(port, output <> data)
      {^port, {:exit_status, status}} -> {status, output}
    after
      15_000 ->
        Port.close(port)
        flunk("migration worker timed out; output: #{output}")
    end
  end

  defp worker_source do
    """
    defmodule TursoEx.MigrationLockWorker.Repo do
      use Ecto.Repo, otp_app: :turso_ex, adapter: TursoEx.Ecto
    end

    defmodule TursoEx.MigrationLockWorker.Bootstrap do
      use Ecto.Migration
      def change, do: :ok
    end

    defmodule TursoEx.MigrationLockWorker.RunOnce do
      use Ecto.Migration
      def up do
        create table(:run_once_markers) do
          add(:value, :integer, null: false)
        end
        execute("INSERT INTO run_once_markers(value) VALUES (1)")
        IO.puts("RUN_ONCE_LOCKED")
        Process.sleep(700)
      end
      def down, do: drop(table(:run_once_markers))
    end

    defmodule TursoEx.MigrationLockWorker.Fail do
      use Ecto.Migration
      def change do
        IO.puts("EXPECTED_FAILURE")
        raise "synthetic migration failure"
      end
    end

    defmodule TursoEx.MigrationLockWorker.Recover do
      use Ecto.Migration
      def up do
        create table(:recovered_markers) do
          add(:value, :integer, null: false)
        end
        execute("INSERT INTO recovered_markers(value) VALUES (1)")
        IO.puts("RECOVERY_MIGRATION_RAN")
      end
      def down, do: drop(table(:recovered_markers))
    end

    [path, mode] = System.argv()
    {:ok, _} = Application.ensure_all_started(:turso_ex)
    {:ok, repo} = TursoEx.MigrationLockWorker.Repo.start_link(database: path, pool_size: 1)
    Process.unlink(repo)

    run = fn version, migration ->
      Ecto.Migrator.up(TursoEx.MigrationLockWorker.Repo, version, migration,
        log: false,
        database: path
      )
    end

    case mode do
      "bootstrap" ->
        run.(1, TursoEx.MigrationLockWorker.Bootstrap)
        IO.puts("BOOTSTRAP_DONE")

      "run_once" ->
        run.(2, TursoEx.MigrationLockWorker.RunOnce)

      "fail_then_recover" ->
        failure =
          try do
          run.(3, TursoEx.MigrationLockWorker.Fail)
            :unexpected_success
          rescue
            _error -> :failed
          end

        if failure == :unexpected_success, do: raise("expected migration failure did not occur")
        IO.puts("FAILURE_CAUGHT")

        run.(3, TursoEx.MigrationLockWorker.Recover)

      "repeat" ->
        run.(3, TursoEx.MigrationLockWorker.Recover)
        IO.puts("REPEAT_DONE")
    end

    Supervisor.stop(repo)
    """
  end

  defp temp_path(prefix),
    do:
      Path.join(System.tmp_dir!(), "turso_ex_#{prefix}_#{System.unique_integer([:positive])}.db")

  defp cleanup(path, script) do
    File.rm(script)

    Enum.each(
      [path, path <> "-wal", path <> "-shm", path <> ".turso-ex-migration.lock"],
      &File.rm/1
    )
  end
end
