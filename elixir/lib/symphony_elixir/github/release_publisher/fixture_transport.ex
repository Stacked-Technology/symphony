defmodule SymphonyElixir.GitHub.ReleasePublisher.FixtureTransport do
  @moduledoc """
  Opt-in REST transport for a single pre-provisioned public release fixture.

  Construct this context in the trusted publisher runtime. The credential
  source must supply tokens for the already-authorized publishing and ruleset
  readback identities and attest their numeric actor IDs. The publishing
  identity must lack the authority to change the ruleset. The fixture
  administrator supplies the snapshot and ruleset ID independently and keeps
  the ruleset and refs in place throughout the proof and while any dispatched
  POST could take effect, including after an ambiguous response. A trusted local operator may instead
  supply an explicit `:operator_request` callback backed by a preverified
  account and its local CLI. That opt-in model relies on the operator to keep
  administrative actions separate and does not attest distinct identities.
  The callback stays behind the same exact path, payload and ruleset checks.
  """

  @behaviour SymphonyElixir.GitHub.ReleasePublisher.Transport

  alias SymphonyElixir.GitHub.ReleasePublisher
  alias SymphonyElixir.GitHub.ReleasePublisher.FixtureHTTP

  # The coordinator's 5 s call includes three observation reads and the
  # publication scope. Leave time for the durable journal and process calls.
  @read_ms 500
  @publication_ms 3_000
  @scope {__MODULE__, :publication}

  @enforce_keys [:identity, :repository, :refs, :reads, :pulls, :body, :ruleset_id, :actor_id, :credential_source]
  defstruct @enforce_keys ++ [wire: {Mint.HTTP, &Mint.HTTP.connect/4}, operator_request: nil]

  @opaque t :: %__MODULE__{}
  @type credential_purpose :: :publication | :ruleset_readback
  @type credential_source :: (credential_purpose() -> {:ok, pos_integer(), String.t()} | {:error, term()})

  @spec new(keyword()) :: {:ok, t()} | {:error, :invalid_fixture_options}
  def new(opts) do
    with %{repository: repo, target: target, base: base, head: head, tree: tree} = snapshot
         when map_size(snapshot) == 5 <- opts[:snapshot],
         %{candidate_namespace: namespace, ruleset_id: ruleset_id, actor_id: actor, credential_source: source} <- Map.new(opts),
         true <- repository?(repo) and branch?(target) and branch?(namespace),
         true <- target != namespace and not String.starts_with?(target, namespace <> "/"),
         true <- Enum.all?([base, head, tree], &sha?/1),
         true <- positive_integer?(ruleset_id) and positive_integer?(actor),
         true <- transport_source?(source, opts[:operator_request]) do
      branch = namespace <> "/" <> head
      prefix = "/repos/" <> repo
      pulls = prefix <> "/pulls"

      {:ok,
       %__MODULE__{
         identity: make_ref(),
         repository: repo,
         refs: %{target => base, branch => head},
         reads:
           MapSet.new([
             prefix <> "/branches/" <> encode_branch(target),
             prefix <> "/branches/" <> encode_branch(branch),
             prefix <> "/git/commits/" <> head,
             pulls <> "?" <> ReleasePublisher.pulls_query(repo, branch, target)
           ]),
         pulls: pulls,
         body: ReleasePublisher.fixture_body(snapshot, branch),
         ruleset_id: ruleset_id,
         actor_id: actor,
         credential_source: source,
         operator_request: opts[:operator_request]
       }}
    else
      _ -> {:error, :invalid_fixture_options}
    end
  end

  defp transport_source?(source, operator), do: is_function(source, 1) or is_function(operator, 4)

  @doc """
  Read back the configured ruleset and return a sanitized reason if it cannot
  prove immutable refs. The publication path repeats this read before each
  callback, including retry and reconciliation. The readback credential is
  used only for the single configured ruleset endpoint.
  """
  @spec verify_fixture(t()) :: :ok | {:error, term()}
  def verify_fixture(context), do: verify_ruleset(context, now() + publication_budget(context))

  @impl true
  def request(context, :get, path, nil) do
    if MapSet.member?(context.reads, path) do
      perform(context, :get, path, nil, read_deadline(context))
    else
      {:error, :out_of_scope}
    end
  end

  def request(%__MODULE__{pulls: path, body: body, identity: id} = context, :post, path, body) do
    case Process.get(@scope) do
      {^id, deadline, :available} ->
        Process.put(@scope, {id, deadline, :consumed})
        perform(context, :post, path, body, deadline)

      _ ->
        {:error, :out_of_scope}
    end
  end

  def request(_context, _method, _path, _body), do: {:error, :out_of_scope}

  @impl true
  def with_frozen_refs(%__MODULE__{repository: repo, refs: refs} = context, repo, refs, callback) do
    deadline = now() + publication_budget(context)

    with nil <- Process.get(@scope),
         :ok <- verify_ruleset(context, deadline),
         true <- now() < deadline do
      Process.put(@scope, {context.identity, deadline, :available})

      try do
        callback.()
      after
        Process.delete(@scope)
      end
    else
      _ -> {:error, :unknown}
    end
  end

  def with_frozen_refs(_context, _repo, _refs, _callback), do: {:error, :unknown}

  defp read_deadline(context) do
    case Process.get(@scope) do
      {id, deadline, _post_state} when id == context.identity -> deadline
      _ -> now() + read_budget(context)
    end
  end

  defp read_budget(%{operator_request: request}) when is_function(request, 4), do: 1_250
  defp read_budget(_context), do: @read_ms
  defp publication_budget(%{operator_request: request}) when is_function(request, 4), do: 4_250
  defp publication_budget(_context), do: @publication_ms

  defp verify_ruleset(context, deadline) do
    path = "/repos/#{context.repository}/rulesets/#{context.ruleset_id}"

    case perform(context, :get, path, nil, deadline, :ruleset_readback) do
      {:ok, 200, %{} = ruleset} when not is_map_key(ruleset, "bypass_actors") ->
        {:error, {:immutable_ref_proof_unavailable, :bypass_actors_not_reported}}

      {:ok, 200, %{"bypass_actors" => [_ | _]}} ->
        {:error, {:immutable_ref_proof_mismatch, :bypass_actors_present}}

      {:ok, 200, ruleset} ->
        if immutable_ruleset?(ruleset, context), do: :ok, else: {:error, :immutable_ref_proof_mismatch}

      {:error, reason} when reason in [:identity_unavailable, :identity_mismatch] ->
        {:error, reason}

      {:error, reason} ->
        {:error, {:immutable_ref_proof_unavailable, reason}}
    end
  end

  defp immutable_ruleset?(
         %{
           "id" => id,
           "source_type" => "Repository",
           "source" => repo,
           "target" => "branch",
           "enforcement" => "active",
           "bypass_actors" => [],
           "conditions" => %{"ref_name" => %{"include" => include, "exclude" => []} = ref_name} = conditions,
           "rules" => rules
         },
         %{ruleset_id: id, repository: repo, refs: refs}
       )
       when map_size(conditions) == 1 and map_size(ref_name) == 2 and is_list(include) and is_list(rules) do
    expected_refs = Enum.map(Map.keys(refs), &("refs/heads/" <> &1))

    Enum.sort(include) == Enum.sort(expected_refs) and immutable_rules?(rules)
  end

  defp immutable_ruleset?(_ruleset, _context), do: false

  defp immutable_rules?(rules) do
    # Rulesets layer their restrictions. Retain independent checks and review
    # rules while requiring a single unambiguous rule for each ref operation.
    freeze_rules =
      Enum.filter(rules, fn
        %{"type" => type} when is_binary(type) -> type in ["update", "deletion"]
        _ -> true
      end)

    # GitHub also serializes the default update restriction without a parameters key.
    case Enum.sort(freeze_rules) do
      [%{"type" => "deletion"}, update] ->
        update in [
          %{"type" => "update"},
          %{"type" => "update", "parameters" => %{"update_allows_fetch_and_merge" => false}}
        ]

      _ ->
        false
    end
  end

  defp perform(context, method, path, body, deadline, purpose \\ :publication) do
    if now() < deadline do
      task = Task.async(fn -> authenticated_request(context, method, path, body, deadline, purpose) end)
      await_request(task, deadline)
    else
      {:error, :deadline}
    end
  end

  defp await_request(task, deadline) do
    case Task.yield(task, max(deadline - now(), 0)) do
      {:ok, result} ->
        if now() < deadline, do: result, else: {:error, :deadline}

      nil ->
        Task.shutdown(task, :brutal_kill)
        {:error, :deadline}
    end
  end

  defp authenticated_request(%{operator_request: request}, method, path, body, deadline, _purpose)
       when is_function(request, 4) do
    request.(method, path, body, max(deadline - now(), 0))
  catch
    _, _ -> {:error, :http_unavailable}
  end

  defp authenticated_request(context, method, path, body, deadline, purpose) do
    with {:ok, token} <- credential(context, purpose) do
      FixtureHTTP.request(context.wire, method, path, body, token, deadline)
    end
  catch
    _, _ -> {:error, :http_unavailable}
  end

  defp credential(context, :publication) do
    case resolve_credential(context.credential_source, :publication) do
      {:ok, actor, token} when actor == context.actor_id -> {:ok, token}
      {:ok, _actor, _token} -> {:error, :identity_mismatch}
      :error -> {:error, :identity_unavailable}
    end
  end

  defp credential(context, :ruleset_readback) do
    with {:ok, publication_token} <- credential(context, :publication) do
      case resolve_credential(context.credential_source, :ruleset_readback) do
        {:ok, actor, token} when actor != context.actor_id and token != publication_token -> {:ok, token}
        {:ok, _actor, _token} -> {:error, :publishing_identity_cannot_prove_ruleset}
        :error -> {:error, :ruleset_identity_unavailable}
      end
    end
  end

  defp resolve_credential(source, purpose) do
    case source.(purpose) do
      {:ok, actor, token} when is_integer(actor) and actor > 0 and is_binary(token) and byte_size(token) in 1..4096 ->
        if Regex.match?(~r/\A[A-Za-z0-9_.-]+\z/, token), do: {:ok, actor, token}, else: :error

      _ ->
        :error
    end
  catch
    _, _ -> :error
  end

  defp now, do: System.monotonic_time(:millisecond)
  defp encode_branch(branch), do: URI.encode(branch, &URI.char_unreserved?/1)
  defp positive_integer?(value), do: is_integer(value) and value > 0
  defp sha?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)

  defp repository?(value) do
    is_binary(value) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9-]*\/[A-Za-z0-9_.-]*[A-Za-z0-9_-][A-Za-z0-9_.-]*\z/, value)
  end

  defp branch?(value) do
    is_binary(value) and Regex.match?(~r/\A[A-Za-z0-9_][A-Za-z0-9_-]*(?:\/[A-Za-z0-9_][A-Za-z0-9_-]*)*\z/, value)
  end
end
