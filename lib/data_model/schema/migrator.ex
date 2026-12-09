
defmodule DataModel.Schema.Migrator do
    @moduledoc """
    Applies pending schema migrations (written by `DataModel.Schema.Generator`)
    against BigQuery: for each entity, ensures the control table exists, finds
    migration files numbered above the last applied version, turns their
    operations into DDL via `DataModel.Schema.DdlBuilder`, and runs each
    statement through `Connection.Odbc.execute/2`.

    Every change is applied automatically — there is no manual-approval gate.
    BigQuery itself still rejects some unsafe changes at execution time (e.g.
    narrowing a column's type, or adding `NOT NULL` to a column with existing
    rows); when that happens, the real BigQuery error is recorded as-is and the
    run stops, rather than this module trying to work around it (no automatic
    backfill/recreate pipeline).

    Callable directly (e.g. from an `iex` session attached to a running
    release, or a one-off script) or through the `mix schema.migrate` task
    — both paths run this exact code.
    """

    require Logger
    alias DataModel.Schema.{Introspector, ControlTable, DdlBuilder}

    @migration_file_regex ~r/^(\d+)_.*\.exs$/
    @table_regex ~r/^[A-Za-z0-9_\-]+(\.[A-Za-z0-9_\-]+){1,2}$/

    @doc """
    Applies every pending migration for a single entity, in version order.
    Stops at the first failing migration.

    If a pending migration creates the table (`:create_table`), the pending
    migrations numbered below the last such one are not run: they would alter a
    table that doesn't exist yet, and the `:create_table` already contains the
    full schema. They are recorded in the control table with `status = "skipped"`.

    ### Parameters:
        - pid: Process. ODBC connection to BigQuery.
        - module: Atom. A module implementing `Cleaning.CleanableTable` and `DataModel.Behaviour`.
        - priv_dir: String. Path to the consuming project's `priv/schema_migrations` directory.
        - control_table: String. Fully-qualified control table name (`dataset.table`).
        - opts: Keyword list. Passed through to `DataModel.Schema.DdlBuilder.build/3` (e.g. `:batch_size`).

    ### Returns:
        - `{:ok, [pos_integer()]}`. Versions applied, in order (possibly empty).
        - `{:error, pos_integer(), String.t()}`. The first version that failed, and BigQuery's error message.
    """
    @spec migrate(pid(), module(), String.t(), String.t(), keyword()) ::
        {:ok, [pos_integer()]} | {:error, pos_integer(), String.t()}
    def migrate(pid, module, priv_dir, control_table, opts \\ []) when is_pid(pid) and is_atom(module) do
        ControlTable.ensure_exists!(pid, control_table)

        business_key = Introspector.business_key(module)
        entity_table = Introspector.table_id(module)
        dir = Path.join(priv_dir, to_string(business_key))
        applied_version = ControlTable.last_applied_version(pid, control_table, business_key) || 0

        {skipped, to_apply} =
            dir
            |> pending_migrations(applied_version)
            |> Enum.map(fn {version, path} -> {version, load_migration(path)} end)
            |> split_superseded()

        Enum.each(skipped, fn {version, migration} ->
            Logger.warning("Migración #{version} de #{business_key} omitida: una migración posterior crea la tabla desde cero")
            ControlTable.record_skipped(pid, control_table, business_key, version, entity_table, migration)
        end)

        to_apply
        |> Enum.reduce_while({:ok, []}, fn {version, migration}, {:ok, applied_so_far} ->
            case run_migration(pid, control_table, business_key, entity_table, version, migration, opts) do
                :ok -> {:cont, {:ok, [version | applied_so_far]}}
                {:error, reason} -> {:halt, {:error, version, reason}}
            end
        end)
        |> case do
            {:ok, applied} -> {:ok, Enum.reverse(applied)}
            error -> error
        end
    end

    @doc """
    Runs `migrate/5` for every module in `modules`, stopping at the first
    entity whose migration fails (fail-fast, so a CI pipeline step reliably
    blocks the deploy).

    ### Parameters:
        - pid: Process. ODBC connection to BigQuery.
        - modules: [module()].
        - priv_dir: String. See `migrate/5`.
        - control_table: String. See `migrate/5`.
        - opts: Keyword list. See `migrate/5`.

    ### Returns:
        - `{:ok, [{module(), [pos_integer()]}]}`. Versions applied per entity.
        - `{:error, module(), pos_integer(), String.t()}`. The entity, version and error that stopped the run.
    """
    @spec migrate_all(pid(), [module()], String.t(), String.t(), keyword()) ::
        {:ok, [{module(), [pos_integer()]}]} | {:error, module(), pos_integer(), String.t()}
    def migrate_all(pid, modules, priv_dir, control_table, opts \\ []) when is_pid(pid) and is_list(modules) do
        modules
        |> Enum.reduce_while({:ok, []}, fn module, {:ok, results} ->
            case migrate(pid, module, priv_dir, control_table, opts) do
                {:ok, applied} -> {:cont, {:ok, [{module, applied} | results]}}
                {:error, version, reason} -> {:halt, {:error, module, version, reason}}
            end
        end)
        |> case do
            {:ok, results} -> {:ok, Enum.reverse(results)}
            error -> error
        end
    end


    @doc """
    Checks whether a BigQuery table exists, through the dataset's
    `INFORMATION_SCHEMA.TABLES`.

    ### Parameters:
        - pid: Process. ODBC connection to BigQuery.
        - table: String. `dataset.table` or `project.dataset.table`.

    ### Returns:
        - Boolean.

    ### Raises:
        - ArgumentError. If `table` doesn't look like `dataset.table` (or `project.dataset.table`).
        - The ODBC error, if the query fails (e.g. the dataset doesn't exist).
    """
    @spec table_exists?(pid(), String.t()) :: boolean()
    def table_exists?(pid, table) when is_pid(pid) and is_binary(table) do
        {dataset, name} = split_table!(table)

        query =
            "SELECT table_name FROM `#{dataset}.INFORMATION_SCHEMA.TABLES` " <>
            "WHERE table_name = '#{name}'"

        EtlCore.Deps.odbc().select(pid, query) != []
    end

    @doc """
    Reads the current columns of a BigQuery table that exists, through the
    dataset's `INFORMATION_SCHEMA.COLUMNS`, in the table's own column order.
    Hidden pseudo-columns (`_PARTITIONTIME`, `_PARTITIONDATE`) are left out.

    ### Parameters:
        - pid: Process. ODBC connection to BigQuery.
        - table: String. `dataset.table` or `project.dataset.table`.

    ### Returns:
        - [map()]. One `%{name, type, mode, partitioning, clustering}` per column: `type`
          as BigQuery reports it (e.g. `"STRING"`, `"NUMERIC(10, 2)"`), `mode` `"REQUIRED"` or
          `"NULLABLE"`, and whether the column partitions or clusters the table. `[]` if the
          table doesn't exist.

    ### Raises:
        - ArgumentError. If `table` doesn't look like `dataset.table` (or `project.dataset.table`).
        - The ODBC error, if the query fails.
    """
    @spec live_schema(pid(), String.t()) :: [map()]
    def live_schema(pid, table) when is_pid(pid) and is_binary(table) do
        {dataset, name} = split_table!(table)

        query =
            "SELECT column_name, data_type, is_nullable, is_partitioning_column, clustering_ordinal_position " <>
            "FROM `#{dataset}.INFORMATION_SCHEMA.COLUMNS` " <>
            "WHERE table_name = '#{name}' AND is_hidden = 'NO' " <>
            "ORDER BY ordinal_position"

        pid
        |> EtlCore.Deps.odbc().select(query)
        |> Enum.map(fn row ->
            %{
                name: Keyword.fetch!(row, :column_name),
                type: Keyword.fetch!(row, :data_type),
                mode: if(Keyword.get(row, :is_nullable) == "NO", do: "REQUIRED", else: "NULLABLE"),
                partitioning: Keyword.get(row, :is_partitioning_column) == "YES",
                clustering: Keyword.get(row, :clustering_ordinal_position) != nil
            }
        end)
    end


    ################
    ### Helper functions
    ################

    #
    # Validates a table name and splits it into its dataset (with the project,
    # if given) and the table's own name.
    #
    # ### Parameters:
    #     - table: String.t(). `dataset.table` or `project.dataset.table`.
    #
    # ### Returns:
    #     - {String.t(), String.t()}. `{"project.dataset" | "dataset", "table"}`.
    #
    # ### Raises:
    #     - ArgumentError. If `table` doesn't have that shape.
    #
    defp split_table!(table) do
        if not Regex.match?(@table_regex, table) do
            raise ArgumentError, "Nombre de tabla inválido: #{inspect(table)}"
        end

        {dataset, [name]} = table |> String.split(".") |> Enum.split(-1)
        {Enum.join(dataset, "."), name}
    end

    #
    # Lists migration files (`<version>_<slug>.exs`) in `dir` numbered above
    # `applied_version`, sorted ascending. Other files in the directory, such as
    # `_schema.json` or `<version>_bigquery_schema.json`, are ignored.
    #
    # ### Parameters:
    #     - dir: String.t(). The entity's migrations directory.
    #     - applied_version: non_neg_integer().
    #
    # ### Returns:
    #     - [{pos_integer(), String.t()}]. `{version, full_path}` pairs. `[]` if the directory doesn't exist yet.
    #
    defp pending_migrations(dir, applied_version) do
        case File.ls(dir) do
            {:ok, files} ->
                files
                |> Enum.map(&parse_migration_file/1)
                |> Enum.filter(& &1)
                |> Enum.filter(fn {version, _file} -> version > applied_version end)
                |> Enum.sort_by(fn {version, _file} -> version end)
                |> Enum.map(fn {version, file} -> {version, Path.join(dir, file)} end)

            {:error, :enoent} ->
                []
        end
    end

    #
    # Extracts the leading version number from a migration file's name.
    #
    # ### Parameters:
    #     - file: String.t(). A file name (not a full path) under an entity's migrations directory.
    #
    # ### Returns:
    #     - {pos_integer(), String.t()} | nil. `nil` for anything that isn't `<digits>_<slug>.exs`.
    #
    defp parse_migration_file(file) do
        case Regex.run(@migration_file_regex, file) do
            [_match, number] -> {String.to_integer(number), file}
            nil -> nil
        end
    end

    #
    # Loads a migration file's content.
    #
    # ### Parameters:
    #     - path: String.t(). Full path to the migration file.
    #
    # ### Returns:
    #     - Map. The migration (`version`, `business_key`, `table`, `generated_at`, `operations`).
    #
    defp load_migration(path) do
        {migration, _bindings} = Code.eval_file(path)
        migration
    end

    #
    # Splits the pending migrations (sorted by version) at the last one that
    # creates the table: every migration before it is superseded, since the
    # `:create_table` already holds the full schema and the earlier ones would
    # alter a table that doesn't exist yet.
    #
    # ### Parameters:
    #     - pending: [{pos_integer(), map()}]. `{version, migration}` pairs, sorted ascending.
    #
    # ### Returns:
    #     - {skipped, to_apply}. Both `[{pos_integer(), map()}]`. `skipped` is `[]` when no
    #       pending migration creates the table.
    #
    defp split_superseded(pending) do
        last_create_index =
            pending
            |> Enum.with_index()
            |> Enum.filter(fn {{_version, migration}, _index} -> creates_table?(migration) end)
            |> List.last()

        case last_create_index do
            nil -> {[], pending}
            {_pair, index} -> Enum.split(pending, index)
        end
    end

    #
    # Whether a migration contains a `:create_table` operation.
    #
    # ### Parameters:
    #     - migration: Map.
    #
    # ### Returns:
    #     - Boolean.
    #
    defp creates_table?(%{operations: operations}), do: Enum.any?(operations, &(&1.op == :create_table))

    #
    # Builds and runs a migration's DDL statements, recording the outcome
    # (applied or failed) in the control table. `migration` is a function
    # parameter so it is visible from `rescue` too (a variable bound inside a
    # `rescue`-guarded body is not), to record it for audit either way.
    #
    # ### Parameters:
    #     - pid: Process. ODBC connection to BigQuery.
    #     - control_table: String.t(). Fully-qualified control table name (`dataset.table`).
    #     - business_key: Atom.
    #     - entity_table: String.t(). The entity's own BigQuery table name.
    #     - version: pos_integer().
    #     - migration: Map. The migration file's own content (`Code.eval_file/1`'s result).
    #     - opts: Keyword list. See `migrate/5`.
    #
    # ### Returns:
    #     - :ok.
    #     - {:error, String.t()}. BigQuery's (or `DdlBuilder`'s) error message.
    #
    defp run_migration(pid, control_table, business_key, entity_table, version, migration, opts) do
        statements = DdlBuilder.build(entity_table, migration.operations, opts)

        Enum.each(statements, &EtlCore.Deps.odbc().execute(pid, &1))
        ControlTable.record_applied(pid, control_table, business_key, version, entity_table, length(statements), migration)
        :ok
    rescue
        error ->
            message = Exception.message(error)
            Logger.error("Migración #{version} de #{business_key} falló: #{message}")
            ControlTable.record_failed(pid, control_table, business_key, version, entity_table, message, migration)
            {:error, message}
    end



end
