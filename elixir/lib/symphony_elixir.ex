defmodule SymphonyElixir do
  @moduledoc """
  Entry point for the Symphony orchestrator.
  """

  @doc """
  Start the agent runtime in the current BEAM node.
  """
  @spec start_link() :: Supervisor.on_start()
  def start_link do
    SymphonyElixir.AgentRuntimeSupervisor.start_link([])
  end
end

defmodule SymphonyElixir.Application do
  @moduledoc """
  OTP application entrypoint that starts core supervisors and workers.
  """

  use Application

  alias SymphonyElixir.{DeliveryBoot, OperatorDeliveryRuntime}
  alias SymphonyElixir.GitHub.RequestLog

  @dialyzer {:nowarn_function, start_burrito_cli: 0}

  @impl true
  def start(_type, _args) do
    if burrito_runtime?() do
      start_burrito_cli()
    else
      start_runtime()
    end
  end

  @doc false
  @spec start_runtime() :: Supervisor.on_start()
  def start_runtime do
    delivery_config = Application.get_env(:symphony_elixir, :delivery_loops)

    operator_config = Application.get_env(:symphony_elixir, :operator_delivery)

    with {:ok, existing} <- DeliveryBoot.child_specs(delivery_config),
         {:ok, delivery_children} <- OperatorDeliveryRuntime.child_specs(operator_config, existing) do
      :ok = SymphonyElixir.LogFile.configure()
      archive_key = System.get_env("LINEAR_ARCHIVE_API_KEY")
      System.delete_env("LINEAR_ARCHIVE_API_KEY")

      children = [
        {Phoenix.PubSub, name: SymphonyElixir.PubSub},
        SymphonyElixir.WorkflowStore,
        {SymphonyElixir.Linear.Archiver, api_key: archive_key},
        SymphonyElixir.AgentRuntimeSupervisor,
        SymphonyElixir.HttpServer,
        SymphonyElixir.StatusDashboard
      ]

      Supervisor.start_link(
        SymphonyElixir.StackedEvents.child_specs(Application.get_env(:symphony_elixir, :stacked_events)) ++
          children ++ admission_children() ++ delivery_children,
        strategy: :one_for_one,
        name: SymphonyElixir.Supervisor
      )
    end
  end

  @impl true
  def stop(_state) do
    :ok = RequestLog.close()
    SymphonyElixir.StatusDashboard.render_offline_status()
    :ok
  end

  defp admission_children do
    case Application.get_env(:symphony_elixir, :admission) do
      nil -> []
      opts when is_list(opts) -> [{SymphonyElixir.Admission, opts}]
    end
  end

  defp start_burrito_cli do
    Task.start_link(fn ->
      SymphonyElixir.CLI.main(
        plain_arguments(),
        &start_runtime/0
      )
    end)
  end

  defp burrito_runtime?, do: System.get_env("__BURRITO") == "1"

  defp plain_arguments, do: Enum.map(:init.get_plain_arguments(), &to_string/1)
end
