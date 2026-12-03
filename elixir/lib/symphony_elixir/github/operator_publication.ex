defmodule SymphonyElixir.GitHub.OperatorPublication do
  @moduledoc """
  Trusted operator entry point for a verified immutable ref and pending draft.

  The host supplies trusted Git callbacks and an absolute private durable draft
  journal. It must configure the repository to hold expensive checks on draft
  creation until separate admission. Nothing here marks ready, dispatches
  checks, or merges. Use one long-lived owner per operator runtime.

  Repeating a confirmed or uncertain draft write only reconciles the existing
  durable intent. A changed target is not eligible for publication regardless
  of local intent state.
  """

  use GenServer

  alias SymphonyElixir.GitHub.{CandidateRef, OperatorDraftCli, PendingBatchPr}

  @type publication :: %{candidate_ref: String.t(), pull_request: PendingBatchPr.draft()}
  @type result :: {:ok, publication()} | {:error, atom()}

  @doc """
  Start the publication owner. Requires `:repository`, `:target`,
  `:candidate_namespace`, `:actor_id`, `:journal`, `:gh_path`, and
  `:candidate_ref` (the trusted CandidateRef adapters). Optional bounded CLI
  runner and timeout are forwarded to OperatorDraftCli.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Publish or reconcile the exact candidate in the configured repository and target."
  @spec publish(pid(), PendingBatchPr.snapshot()) :: result()
  def publish(client, snapshot) do
    GenServer.call(client, {:publish, snapshot}, :infinity)
  catch
    :exit, _ -> {:error, :unknown}
  end

  @impl GenServer
  def init(opts) do
    scope = Keyword.take(opts, [:repository, :target, :candidate_namespace, :actor_id])
    table = :ets.new(__MODULE__, [:set, :protected])
    request = fn method, path, body -> request(table, method, path, body) end

    case start_child(PendingBatchPr, Keyword.merge(scope, journal: opts[:journal], request: request)) do
      {:ok, journal} ->
        git = %{repository: opts[:repository], target: opts[:target], namespace: opts[:candidate_namespace]}
        cli = scope ++ Keyword.take(opts, [:gh_path, :runner, :timeout_ms])
        {:ok, %{git: git, adapters: opts[:candidate_ref], cli: cli, table: table, journal: journal}}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl GenServer
  def handle_call({:publish, snapshot}, _from, state), do: {:reply, scoped_publish(state, snapshot), state}

  @impl GenServer
  def terminate(_reason, state), do: GenServer.stop(state.journal)

  defp scoped_publish(%{git: %{repository: repo, target: target}} = state, snapshot) do
    case snapshot do
      %{repository: ^repo, target: ^target, base: base, head: head, tree: tree} when map_size(snapshot) == 5 ->
        opts = state.cli ++ [base: base, head: head, tree: tree]
        with_cli(opts, false, &prepare_and_open(state, snapshot, opts, &1))

      _ ->
        {:error, :out_of_scope}
    end
  end

  defp prepare_and_open(state, snapshot, opts, read) do
    with {:ok, %{ref: ref}} <- CandidateRef.prepare(state.git, Map.take(snapshot, [:base, :head, :tree]), state.adapters),
         {:ok, draft} <- open(state, snapshot, opts, read) do
      {:ok, %{candidate_ref: ref, pull_request: draft}}
    end
  end

  defp open(state, snapshot, opts, read) do
    true = :ets.insert(state.table, {:current, read, opts})
    PendingBatchPr.open(state.journal, snapshot)
  after
    :ets.delete(state.table, :current)
  end

  defp request(table, method, path, body) do
    case {method, :ets.lookup(table, :current)} do
      {:get, [{:current, read, _}]} ->
        read.(:get, path, body)

      {:post, [{:current, _, opts}]} ->
        # PendingBatchPr calls POST only after its exact intent is written
        # and synced. Reconciliation uses the separate read-only transport.
        with_cli(opts, true, & &1.(:post, path, body))

      _ ->
        {:error, :out_of_scope}
    end
  end

  # Failed child init must be returned as an error rather than asynchronously
  # killing the operator. Successfully started children stay linked.
  defp start_child(module, opts) do
    with {:ok, pid} = started <- GenServer.start(module, opts) do
      Process.link(pid)
      started
    end
  end

  defp with_cli(opts, write, fun) do
    case start_child(OperatorDraftCli, Keyword.put(opts, :allow_create, write)) do
      {:ok, cli} ->
        try do
          fun.(OperatorDraftCli.transport(cli))
        after
          GenServer.stop(cli)
        end

      _ ->
        {:error, :invalid_operator_draft_cli_options}
    end
  end
end
