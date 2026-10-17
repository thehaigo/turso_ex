defmodule TursoEx.StreamTest.Repo do
  use Ecto.Repo,
    otp_app: :turso_ex,
    adapter: TursoEx.Ecto
end

defmodule TursoEx.StreamTest.CreateRows do
  use Ecto.Migration

  def change do
    create table(:stream_rows) do
      add(:value, :text, null: false)
    end
  end
end

defmodule TursoEx.StreamTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL
  alias TursoEx.StreamTest.{CreateRows, Repo}

  test "Ecto streams bounded ordered chunks and releases its cursor after an early halt" do
    path = temp_path("stream")
    {:ok, repo} = Repo.start_link(database: path, pool_size: 1)
    Process.unlink(repo)

    on_exit(fn ->
      if Process.alive?(repo), do: Supervisor.stop(repo)
      cleanup(path)
    end)

    assert :ok = Ecto.Migrator.up(Repo, 1, CreateRows, log: false, database: path)

    for value <- 1..9 do
      assert {:ok, _} =
               SQL.query(Repo, "INSERT INTO stream_rows(value) VALUES (?)", ["row-#{value}"])
    end

    assert {:ok, chunks} =
             Repo.transaction(fn ->
               SQL.stream(
                 Repo,
                 "SELECT value FROM stream_rows ORDER BY id",
                 [],
                 max_rows: 3,
                 max_bytes: 1_024
               )
               |> Enum.to_list()
             end)

    assert Enum.all?(chunks, &(&1.num_rows <= 3))
    assert Enum.flat_map(chunks, & &1.rows) == Enum.map(1..9, &["row-#{&1}"])

    assert {:ok, {first_chunk, count}} =
             Repo.transaction(fn ->
               first_chunk =
                 SQL.stream(Repo, "SELECT value FROM stream_rows ORDER BY id", [], max_rows: 2)
                 |> Enum.take(1)

               {:ok, %{rows: [[count]]}} =
                 SQL.query(Repo, "SELECT COUNT(*) FROM stream_rows", [])

               {first_chunk, count}
             end)

    assert [%{rows: [["row-1"], ["row-2"]], num_rows: 2}] = first_chunk
    assert count == 9

    parent = self()

    slow_consumer =
      Task.async(fn ->
        Repo.transaction(fn ->
          SQL.stream(
            Repo,
            "SELECT value FROM stream_rows WHERE id <= 2 ORDER BY id",
            [],
            max_rows: 1,
            timeout: 100
          )
          |> Enum.map(fn chunk ->
            if chunk.num_rows > 0 do
              send(parent, {:stream_chunk, chunk})
              receive do: (:continue -> chunk)
            else
              chunk
            end
          end)
        end)
      end)

    assert_receive {:stream_chunk, %{rows: [["row-1"]]}}, 1_000

    receive do
      :unexpected_continue -> flunk("stream consumer received an unexpected continue signal")
    after
      150 -> :ok
    end

    send(slow_consumer.pid, :continue)
    assert_receive {:stream_chunk, %{rows: [["row-2"]]}}, 1_000
    send(slow_consumer.pid, :continue)
    assert {:ok, slow_consumer_chunks} = Task.await(slow_consumer, 2_000)

    assert Enum.flat_map(slow_consumer_chunks, & &1.rows) == [["row-1"], ["row-2"]]
  end

  test "read-only stream errors deallocate cleanly and leave the connection usable" do
    path = temp_path("stream_error")
    {:ok, repo} = Repo.start_link(database: path, pool_size: 1)
    Process.unlink(repo)

    on_exit(fn ->
      if Process.alive?(repo), do: Supervisor.stop(repo)
      cleanup(path)
    end)

    assert :ok = Ecto.Migrator.up(Repo, 1, CreateRows, log: false, database: path)
    assert {:ok, _} = SQL.query(Repo, "INSERT INTO stream_rows(value) VALUES (?)", ["retained"])

    assert_raise TursoEx.Error, fn ->
      Repo.transaction(fn ->
        SQL.stream(Repo, "DELETE FROM stream_rows RETURNING value", []) |> Enum.to_list()
      end)
    end

    assert {:ok, %{rows: [["retained"]]}} =
             SQL.query(Repo, "SELECT value FROM stream_rows ORDER BY id", [])

    assert {:ok, _} =
             SQL.query(Repo, "INSERT INTO stream_rows(value) VALUES (?)", [
               String.duplicate("x", 2_048)
             ])

    assert_raise TursoEx.Error, fn ->
      Repo.transaction(fn ->
        SQL.stream(
          Repo,
          "SELECT value FROM stream_rows WHERE id = 2",
          [],
          max_bytes: 1_024
        )
        |> Enum.to_list()
      end)
    end

    assert {:ok, %{rows: [[2]]}} = SQL.query(Repo, "SELECT COUNT(*) FROM stream_rows", [])
  end

  defp temp_path(prefix),
    do:
      Path.join(System.tmp_dir!(), "turso_ex_#{prefix}_#{System.unique_integer([:positive])}.db")

  defp cleanup(path) do
    Enum.each(
      [path, path <> "-wal", path <> "-shm", path <> ".turso-ex-migration.lock"],
      &File.rm/1
    )
  end
end
