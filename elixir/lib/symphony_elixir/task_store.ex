defmodule SymphonyElixir.TaskStore do
  @moduledoc """
  In-memory task store for HTTP-pushed tasks.

  Manages the lifecycle of tasks injected via the HTTP API rather than
  polled from a tracker like Linear. Tasks are stored as Issue structs
  in the memory tracker's application env, making them visible to the
  orchestrator's dispatch loop.
  """

  use GenServer
  require Logger

  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.Orchestrator

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @spec push_task(map()) :: {:ok, String.t()} | {:error, term()}
  def push_task(params), do: push_task(__MODULE__, params)

  @spec push_task(GenServer.server(), map()) :: {:ok, String.t()} | {:error, term()}
  def push_task(server, params) do
    GenServer.call(server, {:push_task, params})
  end

  @spec get_task(String.t()) :: {:ok, map()} | {:error, :not_found}
  def get_task(task_id), do: get_task(__MODULE__, task_id)

  @spec get_task(GenServer.server(), String.t()) :: {:ok, map()} | {:error, :not_found}
  def get_task(server, task_id) do
    GenServer.call(server, {:get_task, task_id})
  end

  @spec cancel_task(String.t()) :: :ok | {:error, :not_found}
  def cancel_task(task_id), do: cancel_task(__MODULE__, task_id)

  @spec cancel_task(GenServer.server(), String.t()) :: :ok | {:error, :not_found}
  def cancel_task(server, task_id) do
    GenServer.call(server, {:cancel_task, task_id})
  end

  # ── GenServer callbacks ──────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    {:ok, %{tasks: %{}}}
  end

  @impl true
  def handle_call({:push_task, params}, _from, state) do
    case validate_params(params) do
      {:ok, task_id, issue} ->
        task_meta = %{
          task_id: task_id,
          issue: issue,
          status: "pending",
          pushed_at: DateTime.utc_now(),
          task_type: Map.get(params, "task_type", "execute")
        }

        state = %{state | tasks: Map.put(state.tasks, task_id, task_meta)}
        sync_memory_tracker(state)
        trigger_refresh()

        Logger.info("Task pushed: task_id=#{task_id} title=#{issue.title}")
        {:reply, {:ok, task_id}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:get_task, task_id}, _from, state) do
    case Map.get(state.tasks, task_id) do
      nil -> {:reply, {:error, :not_found}, state}
      task_meta -> {:reply, {:ok, task_meta}, state}
    end
  end

  def handle_call({:cancel_task, task_id}, _from, state) do
    case Map.get(state.tasks, task_id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      task_meta ->
        updated = %{task_meta | status: "cancelled"}
        state = %{state | tasks: Map.put(state.tasks, task_id, updated)}
        sync_memory_tracker(state)
        Logger.info("Task cancelled: task_id=#{task_id}")
        {:reply, :ok, state}
    end
  end

  # ── Internal helpers ─────────────────────────────────────────────────────

  defp validate_params(params) when is_map(params) do
    task_id = Map.get(params, "task_id")
    title = Map.get(params, "title")
    description = Map.get(params, "description", "")

    cond do
      is_nil(task_id) or task_id == "" ->
        {:error, :missing_task_id}

      is_nil(title) or title == "" ->
        {:error, :missing_title}

      true ->
        issue = %Issue{
          id: task_id,
          identifier: task_id,
          title: title,
          description: build_description(params),
          priority: 1,
          state: "In Progress",
          branch_name: nil,
          url: nil,
          assignee_id: nil,
          assigned_to_worker: true,
          created_at: DateTime.utc_now()
        }

        {:ok, task_id, issue}
    end
  end

  defp validate_params(_params), do: {:error, :invalid_params}

  defp build_description(params) do
    parts = [Map.get(params, "description", "")]

    parts =
      if instructions = Map.get(params, "instructions") do
        parts ++ ["\n\n## Instructions\n\n#{instructions}"]
      else
        parts
      end

    parts =
      if criteria = Map.get(params, "acceptance_criteria") do
        parts ++ ["\n\n## Acceptance Criteria\n\n#{criteria}"]
      else
        parts
      end

    parts =
      if context = Map.get(params, "context") do
        parts ++ ["\n\n## Context\n\n#{context}"]
      else
        parts
      end

    Enum.join(parts)
  end

  defp sync_memory_tracker(state) do
    active_issues =
      state.tasks
      |> Enum.filter(fn {_id, meta} -> meta.status not in ["cancelled", "completed"] end)
      |> Enum.map(fn {_id, meta} -> meta.issue end)

    Application.put_env(:symphony_elixir, :memory_tracker_issues, active_issues)
  end

  defp trigger_refresh do
    case Orchestrator.request_refresh() do
      :unavailable -> Logger.warning("Orchestrator unavailable for refresh after task push")
      _ -> :ok
    end
  end
end
