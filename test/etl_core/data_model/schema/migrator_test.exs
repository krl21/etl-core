defmodule DataModel.Schema.MigratorTest do
    use ExUnit.Case, async: false

    import ExUnit.CaptureLog
    import Mox

    alias DataModel.Schema.Migrator
    alias Connection.OdbcMock

    setup :verify_on_exit!

    defmodule FakeEntity do
        @moduledoc false

        def attr_list, do: []
        def bigquery_config, do: %{table: "dataset.fake_entity"}
        def business_key, do: :fake_entity
    end

    @control_table "dataset.schema_migrations"

    setup do
        priv_dir = Path.join(System.tmp_dir!(), "etl_core_migrator_test_#{System.unique_integer([:positive])}")
        File.mkdir_p!(Path.join(priv_dir, "fake_entity"))
        on_exit(fn -> File.rm_rf!(priv_dir) end)

        %{priv_dir: priv_dir}
    end

    defp write_migration(priv_dir, version, slug, operations) do
        migration = %{version: version, business_key: :fake_entity, table: "dataset.fake_entity", generated_at: "", operations: operations}
        File.write!(Path.join(priv_dir, "fake_entity/#{version}_#{slug}.exs"), inspect(migration, limit: :infinity))
    end

    describe "table_exists?/2" do
        test "queries the dataset's INFORMATION_SCHEMA.TABLES" do
            expect(OdbcMock, :select, fn _pid, query ->
                assert query =~ "`dataset.INFORMATION_SCHEMA.TABLES`"
                assert query =~ "table_name = 'fake_entity'"
                [[{:table_name, "fake_entity"}]]
            end)

            assert Migrator.table_exists?(self(), "dataset.fake_entity")
        end

        test "returns false when no row comes back" do
            expect(OdbcMock, :select, fn _pid, _query -> [] end)
            refute Migrator.table_exists?(self(), "project.dataset.fake_entity")
        end

        test "an invalid table name raises" do
            assert_raise ArgumentError, ~r/Nombre de tabla inválido/, fn ->
                Migrator.table_exists?(self(), "not a table")
            end
        end
    end

    describe "live_schema/2" do
        test "reads the table's columns from INFORMATION_SCHEMA.COLUMNS" do
            expect(OdbcMock, :select, fn _pid, query ->
                assert query =~ "`project.dataset.INFORMATION_SCHEMA.COLUMNS`"
                assert query =~ "table_name = 'fake_entity'"
                assert query =~ "is_hidden = 'NO'"

                [
                    [column_name: "unique_id", data_type: "STRING", is_nullable: "NO", is_partitioning_column: "NO"],
                    [column_name: "fecha", data_type: "DATE", is_nullable: "YES", is_partitioning_column: "YES", clustering_ordinal_position: "1"]
                ]
            end)

            assert Migrator.live_schema(self(), "project.dataset.fake_entity") == [
                %{name: "unique_id", type: "STRING", mode: "REQUIRED", partitioning: false, clustering: false},
                %{name: "fecha", type: "DATE", mode: "NULLABLE", partitioning: true, clustering: true}
            ]
        end
    end

    describe "migrate/5" do
        test "pending migrations before the last create_table are skipped, not run", %{priv_dir: priv_dir} do
            column = %{name: "nombre", type: "STRING", mode: "REQUIRED", description: nil}

            write_migration(priv_dir, 1, "create_table", [%{op: :create_table, columns: [column]}])
            write_migration(priv_dir, 2, "add_column_email", [%{op: :add_column, column: %{column | name: "email", mode: "NULLABLE"}}])
            write_migration(priv_dir, 3, "recreate_table", [%{op: :create_table, columns: [column]}])

            # Version 1 already applied; 2 is pending but superseded by 3.
            expect(OdbcMock, :select, fn _pid, _query -> [[{:version, "1"}]] end)

            {:ok, executed} = Agent.start_link(fn -> [] end)

            stub(OdbcMock, :execute, fn _pid, statement ->
                Agent.update(executed, &[statement | &1])
                :ok
            end)

            log = capture_log(fn ->
                assert {:ok, [3]} = Migrator.migrate(self(), FakeEntity, priv_dir, @control_table)
            end)

            assert log =~ "Migración 2 de fake_entity omitida"

            statements = executed |> Agent.get(& &1) |> Enum.reverse()
            refute Enum.any?(statements, &(&1 =~ "ADD COLUMN"))
            assert Enum.any?(statements, &(&1 =~ "CREATE TABLE IF NOT EXISTS dataset.fake_entity (nombre STRING NOT NULL)"))
            assert Enum.any?(statements, &(&1 =~ "2," and &1 =~ ~s("skipped")))
            assert Enum.any?(statements, &(&1 =~ "3," and &1 =~ ~s("applied")))
        end

        test "without a pending create_table every pending migration runs in order", %{priv_dir: priv_dir} do
            column = %{name: "email", type: "STRING", mode: "NULLABLE", description: nil}
            write_migration(priv_dir, 2, "add_column_email", [%{op: :add_column, column: column}])

            expect(OdbcMock, :select, fn _pid, _query -> [[{:version, "1"}]] end)
            stub(OdbcMock, :execute, fn _pid, _statement -> :ok end)

            assert {:ok, [2]} = Migrator.migrate(self(), FakeEntity, priv_dir, @control_table)
        end

        test "files that are not .exs migrations are ignored", %{priv_dir: priv_dir} do
            column = %{name: "email", type: "STRING", mode: "NULLABLE", description: nil}
            write_migration(priv_dir, 2, "add_column_email", [%{op: :add_column, column: column}])
            File.write!(Path.join(priv_dir, "fake_entity/2_bigquery_schema.json"), "[]")
            File.write!(Path.join(priv_dir, "fake_entity/_schema.json"), "[]")

            expect(OdbcMock, :select, fn _pid, _query -> [[{:version, "1"}]] end)
            stub(OdbcMock, :execute, fn _pid, _statement -> :ok end)

            assert {:ok, [2]} = Migrator.migrate(self(), FakeEntity, priv_dir, @control_table)
        end
    end
end
