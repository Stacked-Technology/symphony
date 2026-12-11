defmodule SymphonyElixir.Codex.DynamicTool do
  @moduledoc """
  Dispatches client-side tool calls to the configured tracker adapter.
  """

  alias SymphonyElixir.{Config, OperatorBlockers, Tracker}

  @spec execute(String.t() | nil, term(), map(), keyword()) :: map()
  def execute(tool, arguments, binding, opts \\ []) do
    Tracker.execute_bound_agent_tool(binding, tool, arguments, opts)
  end

  @completion_tool "symphony_finish_work"

  def completion_tool, do: @completion_tool

  @spec bind(boolean()) :: map()
  def bind(enable_completion \\ false)

  def bind(enable_completion) do
    binding = Tracker.bind_agent_tools()

    blocker =
      if Config.settings!().agent.blocker_store_path, do: [OperatorBlockers.tool_spec()], else: []

    completion =
      if enable_completion do
        [
          %{
            "name" => @completion_tool,
            "description" =>
              "Signal that local work is committed and ready for the trusted submission hook. Report downstream checks in your final answer, not as worker blockers.",
            "inputSchema" => %{
              "type" => "object",
              "properties" => %{},
              "additionalProperties" => false
            }
          }
        ]
      else
        []
      end

    %{binding | tool_specs: binding.tool_specs ++ blocker ++ completion}
  end
end
