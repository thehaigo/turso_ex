defmodule TursoExTest.EctoRepo do
  use Ecto.Repo,
    otp_app: :turso_ex,
    adapter: TursoEx.Ecto
end

defmodule TursoExTest.Note do
  use Ecto.Schema

  schema "notes" do
    field(:body, :string)
    field(:payload, :binary)
  end
end

defmodule TursoExTest.CreateNotes do
  use Ecto.Migration

  def change do
    create table(:notes) do
      add(:body, :string, null: false)
      add(:payload, :binary)
    end
  end
end

defmodule TursoExTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias TursoExTest.{EctoRepo, Note}

  test "DBConnection executes local SQL and rolls back nested work" do
    path = Path.join(System.tmp_dir!(), "turso_ex_#{System.unique_integer([:positive])}.db")
    {:ok, pool} = TursoEx.start_link(database: path, pool_size: 1)
    Process.unlink(pool)

    on_exit(fn ->
      Supervisor.stop(pool)
      File.rm(path)
      File.rm(path <> "-wal")
      File.rm(path <> "-shm")
    end)

    assert {:ok, %TursoEx.Result{}} =
             TursoEx.execute(pool, "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT)")

    assert {:ok, %TursoEx.Result{num_rows: 1}} =
             TursoEx.execute(pool, "INSERT INTO notes(body) VALUES (?)", ["saved"])

    assert {:error, :rollback_check} =
             DBConnection.transaction(pool, fn connection ->
               assert {:ok, %TursoEx.Result{num_rows: 1}} =
                        TursoEx.execute(connection, "INSERT INTO notes(body) VALUES (?)", [
                          "discarded"
                        ])

               DBConnection.rollback(connection, :rollback_check)
             end)

    assert {:ok, %TursoEx.Result{rows: [["saved"]], num_rows: 1}} =
             TursoEx.query(pool, "SELECT body FROM notes ORDER BY id")
  end

  test "Ecto Repo runs a migration and performs schema-backed reads and writes" do
    path = Path.join(System.tmp_dir!(), "turso_ex_ecto_#{System.unique_integer([:positive])}.db")
    {:ok, repo} = EctoRepo.start_link(database: path, pool_size: 1)
    Process.unlink(repo)

    on_exit(fn ->
      Supervisor.stop(repo)
      File.rm(path)
      File.rm(path <> "-wal")
      File.rm(path <> "-shm")
    end)

    assert :ok =
             Ecto.Migrator.up(EctoRepo, 1, TursoExTest.CreateNotes,
               log: false,
               database: path
             )

    payload = <<0, 1, 255, 128>>

    assert %Note{id: id, body: "created through Ecto", payload: ^payload} =
             EctoRepo.insert!(%Note{body: "created through Ecto", payload: payload})

    assert %Note{id: ^id, payload: ^payload} = EctoRepo.get!(Note, id)
    assert [%Note{id: ^id}] = EctoRepo.all(Note)

    selected = from(note in Note, where: note.id == ^id, select: %{id: note.id})

    cte_update =
      from(note in Note)
      |> with_cte("selected_notes", as: ^selected)
      |> where(
        [note],
        note.id in subquery(
          from(selected_note in "selected_notes", select: field(selected_note, :id))
        )
      )

    assert {1, _} = EctoRepo.update_all(cte_update, set: [body: "updated through CTE"])
    assert %Note{body: "updated through CTE"} = EctoRepo.get!(Note, id)

    cte_delete =
      from(note in Note)
      |> with_cte("selected_notes", as: ^selected)
      |> where(
        [note],
        note.id in subquery(
          from(selected_note in "selected_notes", select: field(selected_note, :id))
        )
      )

    assert {1, _} = EctoRepo.delete_all(cte_delete)
    assert [] = EctoRepo.all(Note)
  end

  test "a post-authentication token survives database handle reconnects in memory" do
    path =
      Path.join(
        System.tmp_dir!(),
        "turso_ex_token_reconnect_#{System.unique_integer([:positive])}.db"
      )

    opts = [database: path, remote_url: "http://127.0.0.1:9", auth_token: nil, pool_size: 1]
    {:ok, pool} = TursoEx.start_link(opts)
    Process.unlink(pool)

    assert {:ok, _result} = TursoEx.query(pool, "SELECT 1")
    assert :ok = TursoEx.update_token(opts, "synthetic-reconnect-token")
    Supervisor.stop(pool)

    {:ok, reopened_pool} = TursoEx.start_link(opts)
    Process.unlink(reopened_pool)

    try do
      assert {:ok, _result} = TursoEx.query(reopened_pool, "SELECT 1")

      assert {:error, %TursoEx.Error{code: :sync_pull, message: message}} =
               TursoEx.sync(reopened_pool)

      refute message =~ "sync auth token is not available"
      refute message =~ "synthetic-reconnect-token"
    after
      Supervisor.stop(reopened_pool)
      File.rm(path)
      File.rm(path <> "-wal")
      File.rm(path <> "-shm")
    end
  end

  test "an unauthenticated sync-ready database accepts offline writes and survives failed sync and restart" do
    path =
      Path.join(System.tmp_dir!(), "turso_ex_offline_#{System.unique_integer([:positive])}.db")

    opts = [database: path, remote_url: "http://127.0.0.1:9", auth_token: nil, pool_size: 1]
    {:ok, pool} = TursoEx.start_link(opts)
    Process.unlink(pool)

    on_exit(fn ->
      if Process.alive?(pool), do: Supervisor.stop(pool)
      File.rm(path)
      File.rm(path <> "-wal")
      File.rm(path <> "-shm")
    end)

    assert {:ok, %TursoEx.Result{}} =
             TursoEx.execute(pool, "CREATE TABLE offline_notes (body TEXT NOT NULL)")

    assert {:ok, %TursoEx.Result{num_rows: 1}} =
             TursoEx.execute(pool, "INSERT INTO offline_notes(body) VALUES (?)", ["local draft"])

    assert :ok = TursoEx.update_token(opts, "synthetic-test-token")
    assert {:error, %TursoEx.Error{code: :sync_pull, message: message}} = TursoEx.sync(pool)

    assert String.starts_with?(message, "Cloud pull failed") or
             String.starts_with?(message, "Cloud pull timed out")

    refute message =~ "synthetic-test-token"

    assert {:ok, %TursoEx.Result{rows: [["local draft"]]}} =
             TursoEx.query(pool, "SELECT body FROM offline_notes")

    Supervisor.stop(pool)
    {:ok, restarted_pool} = TursoEx.start_link(opts)
    Process.unlink(restarted_pool)

    try do
      assert {:ok, %TursoEx.Result{rows: [["local draft"]]}} =
               TursoEx.query(restarted_pool, "SELECT body FROM offline_notes")
    after
      Supervisor.stop(restarted_pool)
    end
  end
end
