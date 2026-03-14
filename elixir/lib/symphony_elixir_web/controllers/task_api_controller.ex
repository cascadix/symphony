defmodule SymphonyElixirWeb.TaskApiController do
  @moduledoc """
  HTTP push API for dispatching tasks to Symphony.

  Bypasses the Linear polling loop — tasks are pushed directly into
  the orchestrator's state machine via the in-memory tracker.

  Endpoints:
    POST   /api/v1/tasks          — dispatch a new task
    GET    /api/v1/tasks/:task_id  — query task status
    DELETE /api/v1/tasks/:task_id  — cancel a running task
  """

  use Phoenix.Controller, formats: [:json]

  alias Plug.Conn
  alias SymphonyElixir.TaskStore
  alias SymphonyElixirWeb.{Endpoint, Presenter}

  @spec create(Conn.t(), map()) :: Conn.t()
  def create(conn, params) do
    case TaskStore.push_task(params) do
      {:ok, task_id} ->
        conn
        |> put_status(202)
        |> json(%{
          task_id: task_id,
          status: "accepted",
          message: "Task dispatched to orchestrator"
        })

      {:error, :missing_task_id} ->
        error_response(conn, 400, "missing_task_id", "task_id is required")

      {:error, :missing_title} ->
        error_response(conn, 400, "missing_title", "title is required")

      {:error, reason} ->
        error_response(conn, 400, "invalid_request", inspect(reason))
    end
  end

  @spec show(Conn.t(), map()) :: Conn.t()
  def show(conn, %{"task_id" => task_id}) do
    # First check the task store for push metadata
    task_meta =
      case TaskStore.get_task(task_id) do
        {:ok, meta} -> meta
        {:error, :not_found} -> nil
      end

    # Then check the orchestrator for live execution status
    orchestrator = Endpoint.config(:orchestrator) || SymphonyElixir.Orchestrator
    snapshot_timeout = Endpoint.config(:snapshot_timeout_ms) || 15_000

    case Presenter.issue_payload(task_id, orchestrator, snapshot_timeout) do
      {:ok, live_status} ->
        payload =
          if task_meta do
            Map.merge(live_status, %{
              task_type: task_meta.task_type,
              pushed_at: DateTime.to_iso8601(task_meta.pushed_at)
            })
          else
            live_status
          end

        json(conn, payload)

      {:error, :issue_not_found} ->
        if task_meta do
          # Task was pushed but not yet picked up or already finished
          json(conn, %{
            task_id: task_id,
            status: task_meta.status,
            task_type: task_meta.task_type,
            pushed_at: DateTime.to_iso8601(task_meta.pushed_at)
          })
        else
          error_response(conn, 404, "task_not_found", "Task not found")
        end
    end
  end

  @spec delete(Conn.t(), map()) :: Conn.t()
  def delete(conn, %{"task_id" => task_id}) do
    case TaskStore.cancel_task(task_id) do
      :ok ->
        json(conn, %{task_id: task_id, status: "cancelled"})

      {:error, :not_found} ->
        error_response(conn, 404, "task_not_found", "Task not found")
    end
  end

  @spec method_not_allowed(Conn.t(), map()) :: Conn.t()
  def method_not_allowed(conn, _params) do
    error_response(conn, 405, "method_not_allowed", "Method not allowed")
  end

  defp error_response(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(%{error: %{code: code, message: message}})
  end
end
