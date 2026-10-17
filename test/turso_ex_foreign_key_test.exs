defmodule TursoEx.ForeignKeyTest.Repo do
  use Ecto.Repo,
    otp_app: :turso_ex,
    adapter: TursoEx.Ecto
end

defmodule TursoEx.ForeignKeyTest.Parent do
  use Ecto.Schema

  schema "fk_parents" do
    field(:name, :string)
  end
end

defmodule TursoEx.ForeignKeyTest.RestrictedChild do
  use Ecto.Schema

  schema "fk_restricted_children" do
    field(:parent_id, :integer)
  end
end

defmodule TursoEx.ForeignKeyTest.CascadeChild do
  use Ecto.Schema

  schema "fk_cascade_children" do
    field(:parent_id, :integer)
  end
end

defmodule TursoEx.ForeignKeyTest.CreateTables do
  use Ecto.Migration

  def change do
    create table(:fk_parents) do
      add(:name, :string, null: false)
    end

    create table(:fk_restricted_children) do
      add(:parent_id, references(:fk_parents, on_delete: :restrict), null: false)
    end

    create table(:fk_cascade_children) do
      add(:parent_id, references(:fk_parents, on_delete: :delete_all), null: false)
    end
  end
end

defmodule TursoEx.ForeignKeyTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL
  alias TursoEx.ForeignKeyTest.{CascadeChild, CreateTables, Parent, Repo, RestrictedChild}

  test "managed connections enforce foreign keys while direct Native connections keep Turso defaults" do
    path = temp_path("foreign_keys")
    start_repo(path, pool_size: 2)
    on_exit(fn -> cleanup(path) end)

    assert :ok = Ecto.Migrator.up(Repo, 1, CreateTables, log: false, database: path)
    assert_two_checked_out_connections_have_foreign_keys()

    parent = Repo.insert!(%Parent{name: "synthetic"})

    assert {:error, %TursoEx.Error{message: "FOREIGN KEY constraint failed"}} =
             SQL.query(Repo, "INSERT INTO fk_restricted_children (parent_id) VALUES (?)", [-100])

    assert {:ok, %{rows: [[0]]}} =
             SQL.query(Repo, "SELECT COUNT(*) FROM fk_restricted_children", [])

    restricted_child = Repo.insert!(%RestrictedChild{parent_id: parent.id})

    assert {:error, %TursoEx.Error{message: "FOREIGN KEY constraint failed"}} =
             SQL.query(Repo, "UPDATE fk_restricted_children SET parent_id = ?", [-100])

    assert {:error, %TursoEx.Error{message: "FOREIGN KEY constraint failed"}} =
             SQL.query(Repo, "DELETE FROM fk_parents WHERE id = ?", [parent.id])

    assert Repo.get!(RestrictedChild, restricted_child.id).parent_id == parent.id

    cascade_parent = Repo.insert!(%Parent{name: "cascade"})
    Repo.insert!(%CascadeChild{parent_id: cascade_parent.id})
    assert %Parent{} = Repo.delete!(cascade_parent)

    assert {:ok, %{rows: [[0]]}} =
             SQL.query(Repo, "SELECT COUNT(*) FROM fk_cascade_children WHERE parent_id = ?", [
               cascade_parent.id
             ])

    stop_repo()

    assert {:ok, database} = TursoEx.Native.open_local(path)
    assert {:ok, connection} = TursoEx.Native.connect(database)

    assert {:ok, {_columns, [[0]]}} =
             TursoEx.Native.query_rows(connection, "PRAGMA foreign_keys", [])

    assert :ok = TursoEx.Native.close_connection(connection)
    assert :ok = TursoEx.Native.close_database(database)
  end

  defp assert_two_checked_out_connections_have_foreign_keys do
    parent = self()

    tasks =
      for _ <- 1..2 do
        Task.async(fn ->
          Repo.checkout(fn ->
            result = SQL.query!(Repo, "PRAGMA foreign_keys", [])
            send(parent, {:foreign_key_status, self(), result.rows})

            receive do
              :release -> result.rows
            after
              5_000 -> flunk("timed out waiting for foreign-key connection release")
            end
          end)
        end)
      end

    checked_out =
      for _ <- 1..2 do
        assert_receive {:foreign_key_status, pid, [[1]]}, 5_000
        pid
      end

    Enum.each(checked_out, &send(&1, :release))
    assert Enum.map(tasks, &Task.await(&1, 5_000)) == [[[1]], [[1]]]
  end

  defp start_repo(path, opts) do
    {:ok, repo} = Repo.start_link(Keyword.merge(opts, database: path))
    Process.unlink(repo)
    :ok
  end

  defp stop_repo do
    if Process.whereis(Repo), do: Supervisor.stop(Repo)
  end

  defp cleanup(path) do
    stop_repo()
    Enum.each([path, path <> "-wal", path <> "-shm"], &File.rm/1)
  end

  defp temp_path(prefix),
    do:
      Path.join(
        System.tmp_dir!(),
        "turso_ex_#{prefix}_#{System.unique_integer([:positive])}.db"
      )
end
