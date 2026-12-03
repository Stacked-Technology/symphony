defmodule SymphonyElixir.ReleaseCoordinator do
  @moduledoc """
  Opt-in coordinator for requesting publication of one validated source snapshot.

  Start explicitly with a trusted repository and target, a `:read_validation`
  function such as `&SymphonyElixir.Admission.status/1`, and a `:publisher`
  module and context as `{module, context}`. The validation reader must return
  the accepted status from the trusted validation path for the supplied admission
  key and withhold success for revoked or uncertain evidence. Callers submit the
  immutable candidate and its tree, while the coordinator reads the receipt itself.

  Each call makes at most one publication request. Retries are explicit and use
  the same idempotency key for the same snapshot, including after a restart.
  Publication authority and durable deduplication belong to the publisher.
  """

  use GenServer

  alias SymphonyElixir.Admission

  @type snapshot :: %{
          repository: String.t(),
          target: String.t(),
          base: String.t(),
          head: String.t(),
          tree: String.t()
        }
  @type request :: %{
          idempotency_key: String.t(),
          snapshot: snapshot(),
          validation: Admission.receipt()
        }
  @type provider_error :: :stale | :rejected | :unknown
  @type validation_error :: :invalid_candidate | :scope_mismatch | :validation_unconfirmed | :candidate_mismatch
  @type result :: {:ok, String.t()} | {:error, provider_error() | validation_error()}

  defmodule Publisher do
    @moduledoc """
    Trusted publication boundary, separate from validation and coding agents.

    `current_snapshot/2` must resolve the current target base and the exact
    eligible commit and the tree that commit identifies from trusted repository
    state. `publish/2`
    must enforce the same snapshot as a precondition at acceptance, including
    when the base or candidate changes after the observation. Branch protection
    remains the final authority. The adapter requests publication through the
    protected repository workflow and must never bypass its checks or reviews.

    The adapter must deduplicate by idempotency key across calls and restarts,
    including after an ambiguous result. A confirmed request for the same
    snapshot can return its existing reference even if the validation receipt
    has since changed. Bound all I/O and return `{:error, :unknown}` when the
    outcome or the required preconditions cannot be established.
    """

    alias SymphonyElixir.Admission
    alias SymphonyElixir.ReleaseCoordinator

    @callback current_snapshot(context :: term(), Admission.candidate()) ::
                {:ok, ReleaseCoordinator.snapshot()} | {:error, ReleaseCoordinator.provider_error()}
    @callback publish(context :: term(), ReleaseCoordinator.request()) ::
                {:ok, String.t()} | {:error, ReleaseCoordinator.provider_error()}
  end

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @spec publish(GenServer.server(), Admission.key(), Admission.candidate(), String.t()) :: result()
  def publish(server, validation_key, candidate, tree), do: publish(server, validation_key, candidate, tree, 5_000)

  @doc "Publish with a bounded timeout suitable for a locally configured transport."
  @spec publish(GenServer.server(), Admission.key(), Admission.candidate(), String.t(), 1..30_000) :: result()
  def publish(server, validation_key, candidate, tree, timeout) when is_integer(timeout) and timeout in 1..30_000 do
    GenServer.call(server, {:publish, validation_key, candidate, tree}, timeout)
  end

  @impl true
  def init(opts) do
    with {:ok, repository} <- Keyword.fetch(opts, :repository),
         {:ok, target} <- Keyword.fetch(opts, :target),
         true <- nonempty?(repository) and nonempty?(target),
         {:ok, read_validation} when is_function(read_validation, 1) <- Keyword.fetch(opts, :read_validation),
         {:ok, {publisher, context}} when is_atom(publisher) <- Keyword.fetch(opts, :publisher),
         true <- publisher_ready?(publisher) do
      {:ok, %{scope: {repository, target}, read_validation: read_validation, publisher: publisher, context: context}}
    else
      _ -> {:stop, :invalid_release_options}
    end
  end

  @impl true
  def handle_call({:publish, key, candidate, tree}, _from, state) do
    {:reply, request_publication(key, candidate, tree, state), state}
  end

  @impl true
  def format_status(status), do: Map.drop(status, [:state, :message, :log])

  defp request_publication(key, %{repository: repository, target: target, base: base, head: head} = candidate, tree, state)
       when map_size(candidate) == 4 do
    with :ok <- check_scope(state.scope, {repository, target}),
         :ok <- check_ids(key, base, head, tree),
         {:ok, receipt} <- accepted_receipt(state.read_validation, key, candidate),
         snapshot = Map.put(candidate, :tree, tree),
         :ok <- confirm_snapshot(state, candidate, snapshot) do
      intent = {:release_publication, repository, target, base, head, tree}
      idempotency_key = :crypto.hash(:sha256, :erlang.term_to_binary(intent)) |> Base.encode16(case: :lower)
      request = %{idempotency_key: idempotency_key, snapshot: snapshot, validation: receipt}

      publish_request(state, request)
    end
  end

  defp request_publication(_key, _candidate, _tree, _state), do: {:error, :invalid_candidate}

  defp publisher_ready?(publisher) do
    Code.ensure_loaded?(publisher) and function_exported?(publisher, :current_snapshot, 2) and
      function_exported?(publisher, :publish, 2)
  end

  defp publish_request(state, request) do
    case trusted_call(fn -> state.publisher.publish(state.context, request) end) do
      {:ok, reference} when is_binary(reference) and byte_size(reference) > 0 -> {:ok, reference}
      result -> provider_error(result)
    end
  end

  defp check_scope(scope, scope), do: :ok
  defp check_scope(_expected, _actual), do: {:error, :scope_mismatch}

  defp check_ids(key, base, head, tree) do
    if nonempty?(key) and valid_sha?(base) and valid_sha?(head) and valid_sha?(tree) and
         byte_size(base) == byte_size(head) and byte_size(head) == byte_size(tree) do
      :ok
    else
      {:error, :invalid_candidate}
    end
  end

  defp accepted_receipt(reader, key, candidate) do
    case trusted_call(fn -> reader.(key) end) do
      {:passed, %{key: ^key, candidate: ^candidate, outcome: :passed} = receipt} ->
        with :ok <- check_receipt_fields(receipt), do: {:ok, receipt}

      _ ->
        {:error, :validation_unconfirmed}
    end
  end

  defp check_receipt_fields(%{attempt: attempt, evidence: evidence}) do
    if nonempty?(attempt) and nonempty?(evidence), do: :ok, else: {:error, :validation_unconfirmed}
  end

  defp check_receipt_fields(_), do: {:error, :validation_unconfirmed}

  defp confirm_snapshot(state, candidate, snapshot) do
    case trusted_call(fn -> state.publisher.current_snapshot(state.context, candidate) end) do
      {:ok, ^snapshot} -> :ok
      {:ok, observed} when is_map(observed) -> {:error, :candidate_mismatch}
      result -> provider_error(result)
    end
  end

  defp trusted_call(call) do
    call.()
  catch
    _, _ -> {:error, :unknown}
  end

  defp provider_error({:error, reason}) when reason in [:stale, :rejected, :unknown], do: {:error, reason}
  defp provider_error(_), do: {:error, :unknown}

  defp nonempty?(value), do: is_binary(value) and byte_size(value) > 0
  defp valid_sha?(sha), do: is_binary(sha) and Regex.match?(~r/\A[0-9a-f]{40}(?:[0-9a-f]{24})?\z/, sha)
end
