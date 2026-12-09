
defmodule DataModel.Schema.Differ do
    @moduledoc """
    Computes the list of schema-change operations needed to go from a
    previously generated BigQuery schema snapshot to the current desired one
    (both as produced by `DataModel.Schema.Introspector.desired_schema/2`).

    This is a pure, offline comparison — it never talks to BigQuery. The
    resulting operations are what `DataModel.Schema.Generator` writes into a
    migration file, and later what `DataModel.Schema.DdlBuilder` turns into
    actual DDL statements.
    """

    require Logger

    @type column :: DataModel.Schema.Introspector.column()
    @type operation :: map()

    @doc """
    Diffs a previous schema snapshot against the current desired one.

    ### Parameters:
        - previous: [column()]. The last generated schema for this entity, or
          `[]` if none exists yet (the entity's very first migration).
        - desired: [column()]. The schema computed right now from `attr_list()`.

    ### Returns:
        - [operation()]. Empty when `previous == desired` (nothing to migrate).
          When `previous == []`, a single `%{op: :create_table, columns: desired}`
          operation. Otherwise, one operation per added, dropped or changed
          column, ordered as: drops, then alters (type/mode/description), then
          adds.

    """
    @spec diff([column()], [column()]) :: [operation()]
    def diff([], desired), do: [%{op: :create_table, columns: desired}]

    def diff(previous, desired) do
        previous_by_name = Map.new(previous, &{&1.name, &1})
        desired_by_name = Map.new(desired, &{&1.name, &1})

        drop_ops =
            previous
            |> Enum.reject(&Map.has_key?(desired_by_name, &1.name))
            |> Enum.map(&%{op: :drop_column, name: &1.name})

        alter_ops =
            desired
            |> Enum.filter(&Map.has_key?(previous_by_name, &1.name))
            |> Enum.flat_map(&alter_operations(Map.fetch!(previous_by_name, &1.name), &1))

        add_ops =
            desired
            |> Enum.reject(&Map.has_key?(previous_by_name, &1.name))
            |> Enum.map(&%{op: :add_column, column: &1})

        drop_ops ++ alter_ops ++ add_ops
    end


    @doc """
    Diffs the schema of a BigQuery table that already exists (as read by
    `DataModel.Schema.Migrator.live_schema/2`) against the current desired one,
    so the migration only contains what really differs from the table.

    Column names are matched case-insensitively, as BigQuery does. Only these
    differences produce an operation:

        - A column in `desired` that is not in the table: `:add_column`.
        - A column in the table that is not in `desired`: `:drop_column`. Partitioning
          and clustering columns are never dropped (BigQuery rejects it), only logged.
        - A column whose base type differs (type parameters such as `STRING(10)` or
          `NUMERIC(10, 2)` are ignored): `:alter_column_type`.
        - A column that is `REQUIRED` in the table and `NULLABLE` in `desired`:
          `:alter_column_mode` to `NULLABLE`. The opposite can't be done on an existing
          table; `DataModel.Schema.Generator` already downgrades those to `NULLABLE`.

    Descriptions are not compared.

    ### Parameters:
        - live: [live_column()]. The table's current columns.
        - desired: [column()]. The schema computed right now from `attr_list()`.

    ### Returns:
        - [operation()]. Empty when the table already matches `desired`. Ordered as:
          drops, then alters, then adds.
    """
    @spec diff_live([map()], [column()]) :: [operation()]
    def diff_live(live, desired) when is_list(live) and is_list(desired) do
        live_by_name = Map.new(live, &{String.downcase(&1.name), &1})
        desired_by_name = Map.new(desired, &{String.downcase(&1.name), &1})

        {kept, dropped} = Enum.split_with(live, &Map.has_key?(desired_by_name, String.downcase(&1.name)))

        {protected, droppable} = Enum.split_with(dropped, &protected_column?/1)

        Enum.each(protected, fn column ->
            Logger.warning("La columna #{column.name} no está en la entidad, pero no se elimina: es de particionado o clustering")
        end)

        drop_ops = Enum.map(droppable, &%{op: :drop_column, name: &1.name})

        alter_ops =
            Enum.flat_map(kept, fn live_column ->
                desired_column = Map.fetch!(desired_by_name, String.downcase(live_column.name))
                live_alter_operations(live_column, desired_column)
            end)

        add_ops =
            desired
            |> Enum.reject(&Map.has_key?(live_by_name, String.downcase(&1.name)))
            |> Enum.map(&%{op: :add_column, column: &1})

        drop_ops ++ alter_ops ++ add_ops
    end


    ################
    ### Helper functions
    ################

    #
    # Compares a column present both in the table and in the desired schema.
    # The operation uses the table's own column name, so it matches BigQuery's
    # casing.
    #
    # ### Parameters:
    #     - live_column: live_column().
    #     - desired_column: column().
    #
    # ### Returns:
    #     - [operation()].
    #
    defp live_alter_operations(live_column, desired_column) do
        []
        |> maybe_append(
            base_type(live_column.type) != base_type(desired_column.type),
            %{op: :alter_column_type, name: live_column.name, type: desired_column.type}
        )
        |> maybe_append(
            live_column.mode == "REQUIRED" and desired_column.mode == "NULLABLE",
            %{op: :alter_column_mode, name: live_column.name, mode: "NULLABLE"}
        )
    end

    #
    # Removes the type parameters BigQuery reports in INFORMATION_SCHEMA
    # (`STRING(10)`, `NUMERIC(10, 2)`), which `DataModel.Schema.TypeMapping` never uses.
    #
    # ### Parameters:
    #     - type: String.t().
    #
    # ### Returns:
    #     - String.t(). Upper-case.
    #
    defp base_type(type) do
        type
        |> String.replace(~r/\(.*\)$/, "")
        |> String.trim()
        |> String.upcase()
    end

    #
    # Whether BigQuery forbids dropping the column (partitioning or clustering column).
    #
    # ### Parameters:
    #     - live_column: live_column().
    #
    # ### Returns:
    #     - Boolean.
    #
    defp protected_column?(live_column) do
        Map.get(live_column, :partitioning, false) or Map.get(live_column, :clustering, false)
    end

    #
    # Compares a column present in both schemas and returns one operation per
    # changed attribute (type, mode, description) — zero, one, two or all three.
    #
    # ### Parameters:
    #     - previous_column: column(). The column as it was in the last snapshot.
    #     - desired_column: column(). The column as it is now.
    #
    # ### Returns:
    #     - [operation()].
    #
    defp alter_operations(%{} = previous_column, %{} = desired_column) do
        []
        |> maybe_append(
            previous_column.type != desired_column.type,
            %{op: :alter_column_type, name: desired_column.name, type: desired_column.type}
        )
        |> maybe_append(
            previous_column.mode != desired_column.mode,
            %{op: :alter_column_mode, name: desired_column.name, mode: desired_column.mode}
        )
        |> maybe_append(
            previous_column.description != desired_column.description,
            %{op: :alter_column_description, name: desired_column.name, description: desired_column.description}
        )
    end

    #
    # Appends `op` to `ops` only when `changed?` is true.
    #
    # ### Parameters:
    #     - ops: [operation()].
    #     - changed?: Boolean.
    #     - op: operation().
    #
    # ### Returns:
    #     - [operation()].
    #
    defp maybe_append(ops, false, _op), do: ops
    defp maybe_append(ops, true, op), do: ops ++ [op]


end
