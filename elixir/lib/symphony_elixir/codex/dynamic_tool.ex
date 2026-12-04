defmodule SymphonyElixir.Codex.DynamicTool do
  @moduledoc """
  Dispatches client-side tool calls to the configured tracker adapter.
  """

  alias SymphonyElixir.{Config, OperatorBlockers, Tracker}

  @spec execute(String.t() | nil, term(), map(), keyword()) :: map()
  def execute(tool, arguments, binding, opts \\ []) do
    Tracker.execute_bound_agent_tool(binding, tool, arguments, opts)
  end

  @spec bind() :: map()
  def bind do
    binding = Tracker.bind_agent_tools()

    if Config.settings!().agent.blocker_store_path do
      %{binding | tool_specs: binding.tool_specs ++ [OperatorBlockers.tool_spec()]}
    else
      binding
    end
  end
end
