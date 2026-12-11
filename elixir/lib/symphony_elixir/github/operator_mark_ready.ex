defmodule SymphonyElixir.GitHub.OperatorMarkReady do
  @moduledoc """
  Mark one published draft ready after the trusted operator's durable phase
  claim. Call only from the `:dispatch` continuation of that claim, never
  from a coding worker or reconciliation tick. Reads and mutation must use a
  bounded authenticated GitHub.com transport which does not retry writes.

  Readiness does not grant admission. Repository rules must hold expensive
  checks even on the ready-for-review event. GitHub's mutation takes a node
  ID, not a compare-and-set base or head. Require an immutable candidate ref,
  coordinate target updates externally, and verify the exact snapshot again
  before admission; an uncertain or stale readback never grants readiness.
  """

  alias SymphonyElixir.GitHub.BranchName

  @query """
  query SymphonyDraftIdentity($owner: String!, $name: String!, $number: Int!) {
    repository(owner: $owner, name: $name) {
      nameWithOwner
      pullRequest(number: $number) {
        id number state isDraft baseRefName baseRefOid headRefName headRefOid
        author { ... on User { databaseId } }
        headRepository { nameWithOwner }
      }
    }
  }
  """

  @mutation """
  mutation SymphonyMarkExactDraftReady($id: ID!) {
    markPullRequestReadyForReview(input: {pullRequestId: $id}) {
      pullRequest { id isDraft }
    }
  }
  """

  @type result :: {:ok, :ready} | {:error, :stale_candidate | :unknown | :invalid_mark_ready_request}

  @doc """
  Performs at most one mutation, then observes authoritative PR state.

  Settings are `:repository`, `:target`, `:candidate_namespace`, and
  `:actor_id`. `read.(candidate)` uses trusted exact batch observation;
  `graphql.(document, variables)` returns decoded GitHub GraphQL responses
  as `{:ok, body}`. Neither adapter may trust worker-provided evidence.
  """
  @spec run(term(), term(), term()) :: result()
  def run(settings, candidate, %{read: read} = adapters) do
    case dispatch(settings, candidate, adapters) do
      :attempted ->
        case observe(read, candidate) do
          {:ok, :draft} -> {:error, :unknown}
          result -> result
        end

      result ->
        result
    end
  end

  def run(_, _, _), do: {:error, :invalid_mark_ready_request}

  @doc """
  Dispatch through the same preflight checks when the caller owns fresh readback.
  `:attempted` means the request was sent or its outcome is uncertain. It is
  never readiness evidence.
  """
  @spec dispatch(term(), term(), term()) :: :attempted | result()
  def dispatch(settings, candidate, %{read: read, graphql: graphql})
      when is_function(read, 1) and is_function(graphql, 2) do
    with {:ok, scope} <- scope(settings, candidate),
         {:ok, :draft} <- observe(read, candidate),
         {:ok, id} <- draft_node(graphql, scope, candidate),
         {:ok, :draft} <- observe(read, candidate) do
      _reply = graphql_request(graphql, @mutation, %{"id" => id})
      :attempted
    end
  end

  def dispatch(_, _, _), do: {:error, :invalid_mark_ready_request}

  defp observe(read, %{base: base} = candidate) do
    case read.(candidate) do
      {:ok, %{candidate: ^candidate, current_base: ^base, state: phase}} when phase in [:draft, :ready] ->
        {:ok, phase}

      {:ok, %{candidate: ^candidate, current_base: observed}} ->
        if sha?(observed) and observed != base, do: {:error, :stale_candidate}, else: {:error, :unknown}

      _ ->
        {:error, :unknown}
    end
  catch
    _, _ -> {:error, :unknown}
  end

  defp draft_node(graphql, %{owner: owner, name: name, actor: actor, branch: branch}, candidate) do
    %{repository: repo, number: number, base: base, target: target, head: head} = candidate
    args = %{"owner" => owner, "name" => name, "number" => number}

    case graphql_request(graphql, @query, args) do
      {:ok,
       %{
         "data" => %{
           "repository" => %{
             "nameWithOwner" => ^repo,
             "pullRequest" => %{
               "id" => id,
               "number" => ^number,
               "state" => "OPEN",
               "isDraft" => true,
               "baseRefName" => ^target,
               "baseRefOid" => ^base,
               "headRefName" => ^branch,
               "headRefOid" => ^head,
               "author" => %{"databaseId" => ^actor},
               "headRepository" => %{"nameWithOwner" => ^repo}
             }
           }
         }
       }}
      when is_binary(id) ->
        if node_id?(id), do: {:ok, id}, else: {:error, :unknown}

      _ ->
        {:error, :unknown}
    end
  end

  defp graphql_request(graphql, document, variables) do
    case graphql.(document, variables) do
      {:ok, body} when is_map(body) and not is_map_key(body, "errors") -> {:ok, body}
      _ -> {:error, :unknown}
    end
  catch
    _, _ -> {:error, :unknown}
  end

  defp scope(
         %{repository: repo, target: target, candidate_namespace: namespace, actor_id: actor},
         %{repository: repo, target: target, number: number, base: base, head: head, tree: tree} = candidate
       )
       when map_size(candidate) == 6 and is_integer(actor) and actor > 0 and
              is_integer(number) and number in 1..2_147_483_647 do
    build_scope(repo, target, namespace, actor, [base, head, tree])
  end

  defp scope(_, _), do: {:error, :invalid_mark_ready_request}

  defp build_scope(repo, target, namespace, actor, [base, head, _] = shas) do
    if repo?(repo) and branch_scope?(target, namespace) and base != head and Enum.all?(shas, &sha?/1) do
      [owner, name] = String.split(repo, "/")
      {:ok, %{owner: owner, name: name, actor: actor, branch: "#{namespace}/#{head}"}}
    else
      {:error, :invalid_mark_ready_request}
    end
  end

  defp branch_scope?(target, namespace) do
    BranchName.valid?(target) and BranchName.valid?(namespace) and namespace != target and
      not String.starts_with?(target, namespace <> "/") and not String.starts_with?(namespace, target <> "/")
  end

  defp sha?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{40}\z/, value)
  defp repo?(value), do: is_binary(value) and Regex.match?(~r/\A[A-Za-z0-9-]+\/[A-Za-z0-9_-][A-Za-z0-9_.-]*\z/, value)

  defp node_id?(value) do
    byte_size(value) in 1..256 and Regex.match?(~r/\A[A-Za-z0-9_\-+\/=]+\z/, value)
  end
end
