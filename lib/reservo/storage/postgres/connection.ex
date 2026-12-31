if Code.ensure_loaded?(Ecto.Adapters.SQL) and Code.ensure_loaded?(Postgrex) do
  defmodule Reservo.Storage.Postgres.Connection do
    @moduledoc false

    alias Ecto.Adapters.SQL
    alias Reservo.Storage.Postgres.Names

    defstruct [:repo, :prefix, :query_options, :snapshot_timeout]

    defmodule Reader do
      @moduledoc false
      defstruct [:connection, :token]
    end

    def snapshot(opts, fun) do
      connection = new(opts)
      repo = connection.repo

      if repo.in_transaction?() do
        read_in_existing_transaction(connection, fun)
      else
        read_in_new_transaction(connection, fun)
      end
      |> normalize_result(:snapshot)
    rescue
      error in [Postgrex.Error, DBConnection.ConnectionError] ->
        {:error, reason(error, :snapshot)}
    end

    def commit(opts, fun) do
      connection = new(opts)
      repo = connection.repo

      if repo.in_transaction?() do
        savepoint(connection, fn -> fun.(connection) end)
        |> normalize_result(:nested_commit)
      else
        repo.transact(fn -> fun.(connection) end, connection.query_options)
        |> normalize_result(:commit)
      end
    rescue
      error in [Postgrex.Error, DBConnection.ConnectionError] ->
        {:error, reason(error, :commit)}
    end

    def read(%Reader{token: token, connection: connection}, fun) do
      case Process.get(token) do
        true -> fun.(connection)
        _ -> {:error, :snapshot_expired}
      end
    end

    def read(_, _), do: {:error, :snapshot_expired}

    def query(%__MODULE__{} = connection, statement, params \\ []) do
      SQL.query(connection.repo, statement, params, connection.query_options)
    end

    def table(%__MODULE__{prefix: prefix}, kind), do: Names.table(prefix, kind)

    defp read_in_existing_transaction(connection, fun) do
      with :ok <- check_isolation(connection) do
        savepoint(connection, fn -> with_reader(connection, fun) end)
      end
    end

    defp read_in_new_transaction(connection, fun) do
      repo = connection.repo

      repo.transact(
        fn ->
          with {:ok, _} <-
                 query(connection, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY") do
            with_reader(connection, fun)
          end
        end,
        Keyword.put(connection.query_options, :timeout, connection.snapshot_timeout)
      )
    end

    defp new(opts) do
      %__MODULE__{
        repo: Keyword.fetch!(opts, :repo),
        prefix: Keyword.get(opts, :prefix, "public"),
        query_options: Keyword.take(opts, [:timeout]),
        snapshot_timeout:
          Keyword.get(opts, :snapshot_timeout, Keyword.get(opts, :timeout, 120_000))
      }
    end

    defp check_isolation(connection) do
      case query(connection, "SHOW transaction_isolation") do
        {:ok, %{rows: [[level]]}} when level in ["repeatable read", "serializable"] -> :ok
        {:ok, _} -> {:error, :snapshot_isolation}
        {:error, _} = error -> error
      end
    end

    defp with_reader(connection, fun) do
      token = make_ref()
      Process.put(token, true)

      try do
        fun.(%Reader{connection: connection, token: token})
      after
        Process.delete(token)
      end
    end

    defp savepoint(connection, fun) do
      with {:ok, _} <- query(connection, "SAVEPOINT reservo_operation") do
        result = run_at_savepoint(connection, fun)

        with :ok <- rollback_if_error(connection, result),
             {:ok, _} <- query(connection, "RELEASE SAVEPOINT reservo_operation") do
          result
        end
      end
    end

    defp run_at_savepoint(connection, fun) do
      fun.()
    catch
      kind, value ->
        stacktrace = __STACKTRACE__
        query(connection, "ROLLBACK TO SAVEPOINT reservo_operation")
        query(connection, "RELEASE SAVEPOINT reservo_operation")
        :erlang.raise(kind, value, stacktrace)
    end

    defp rollback_if_error(connection, {:error, _}) do
      case query(connection, "ROLLBACK TO SAVEPOINT reservo_operation") do
        {:ok, _} -> :ok
        {:error, _} = error -> error
      end
    end

    defp rollback_if_error(_connection, {:ok, _}), do: :ok

    defp normalize_result({:error, %Postgrex.Error{} = error}, operation),
      do: {:error, reason(error, operation)}

    defp normalize_result({:error, %DBConnection.ConnectionError{} = error}, operation),
      do: {:error, reason(error, operation)}

    defp normalize_result({:error, :rollback}, _), do: {:error, :transaction_retry}
    defp normalize_result(result, _operation), do: result

    defp reason(%Postgrex.Error{postgres: %{code: code}}, _)
         when code in [:undefined_column, :undefined_table], do: :migration_required

    defp reason(%Postgrex.Error{postgres: %{code: :exclusion_violation}}, _), do: :slot_taken

    defp reason(%Postgrex.Error{postgres: %{code: code}}, operation)
         when code in [:serialization_failure, :deadlock_detected] do
      if operation == :commit, do: :stale_revision, else: :transaction_retry
    end

    defp reason(%Postgrex.Error{postgres: %{code: :query_canceled}}, :snapshot),
      do: :snapshot_expired

    defp reason(%DBConnection.ConnectionError{}, :commit), do: :commit_unknown
    defp reason(_, _), do: :unavailable
  end
end
