defmodule SymphonyElixir.GitHub.CandidateRefTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.CandidateRef

  @base String.duplicate("a", 40)
  @head String.duplicate("b", 40)
  @tree String.duplicate("c", 40)
  @repo "example/project"
  @target "release/v1.2"
  @namespace "delivery/candidates"
  @ref "refs/heads/#{@namespace}/#{@head}"
  @scope %{repository: @repo, target: @target, namespace: @namespace}
  @candidate %{base: @base, head: @head, tree: @tree}
  @intent Map.merge(@candidate, %{repository: @repo, target: @target, ref: @ref})
  @present {:ok, %{head: @head, immutable: true}}

  test "claims once, creates only the exact immutable ref and verifies it after an uncertain response" do
    adapter = adapters(refs: [:missing, :missing, @present], create: :unknown)
    assert {:ok, @intent} = CandidateRef.prepare(@scope, @candidate, adapter)
    assert_received {:claim, @intent}
    assert_received {:create, @intent}
    refute_received {:create, _}
  end

  test "reuses existing exact refs without writes and refuses collisions or lost immutability" do
    for {result, expected} <- [
          {@present, {:ok, @intent}},
          {{:ok, %{head: @head, immutable: false}}, {:error, :ref_not_immutable}},
          {{:ok, %{head: @tree, immutable: true}}, {:error, :ref_collision}},
          {:unknown, {:error, :ref_status_unknown}}
        ] do
      assert ^expected = CandidateRef.prepare(@scope, @candidate, adapters(refs: [result]))
    end

    assert {:ok, @intent} =
             CandidateRef.prepare(@scope, @candidate, adapters(refs: [:missing, @present], claim: :already_claimed))

    assert {:ok, @intent} = CandidateRef.prepare(@scope, @candidate, adapters(refs: [:missing, @present]))
    refute_received {:create, _}
  end

  test "does not retry if the durable claim exists or the completed create cannot be observed" do
    assert {:error, :creation_unconfirmed} =
             CandidateRef.prepare(@scope, @candidate, adapters(claim: :already_claimed))

    assert {:error, :claim_unconfirmed} = CandidateRef.prepare(@scope, @candidate, adapters(claim: :unknown))
    refute_received {:create, _}

    assert {:error, :creation_unconfirmed} =
             CandidateRef.prepare(@scope, @candidate, adapters(create: :rejected))

    assert_received {:create, @intent}
    refute_received {:create, _}

    assert {:error, :ref_status_unknown} =
             CandidateRef.prepare(@scope, @candidate, adapters(refs: [:missing, :missing, :unknown]))

    assert_received {:create, @intent}
    refute_received {:create, _}
  end

  test "holds stale and unverified inputs before publication and rechecks the base after creation" do
    assert {:error, :base_unverified} = CandidateRef.prepare(@scope, @candidate, adapters(bases: [:unknown]))

    assert {:error, :stale_base} =
             CandidateRef.prepare(@scope, @candidate, adapters(bases: [{:ok, @base}, {:ok, @tree}]))

    assert {:error, :commit_unverified} =
             CandidateRef.prepare(@scope, @candidate, adapters(commit: {:ok, %{head: @head, tree: @base}}))

    refute_received {:create, _}

    assert {:error, :stale_base} =
             CandidateRef.prepare(
               @scope,
               @candidate,
               adapters(bases: [{:ok, @base}, {:ok, @base}, {:ok, @tree}], refs: [:missing, :missing, @present])
             )

    assert_received {:create, @intent}
    refute_received {:create, _}
  end

  test "rejects invalid repo, branch, candidates and adapters before I/O" do
    adapter = adapters()

    for {scope, candidate, provider} <- [
          {nil, @candidate, adapter},
          {%{@scope | repository: "../project"}, @candidate, adapter},
          {%{@scope | target: "@{-1}"}, @candidate, adapter},
          {%{@scope | target: @namespace}, @candidate, adapter},
          {%{@scope | target: @namespace <> "/some"}, @candidate, adapter},
          {%{@scope | target: "delivery"}, @candidate, adapter},
          {@scope, %{@candidate | head: @base}, adapter},
          {@scope, %{@candidate | tree: "not-an-oid"}, adapter},
          {@scope, @candidate, Map.delete(adapter, :create_ref)}
        ] do
      assert {:error, :invalid_candidate_ref_request} = CandidateRef.prepare(scope, candidate, provider)
    end

    refute_received {:claim, _}
    refute_received {:create, _}
  end

  defp adapters(opts \\ []) do
    owner = self()
    refs = :atomics.new(1, [])
    bases = :atomics.new(1, [])
    read_refs = Keyword.get(opts, :refs, [])
    read_bases = Keyword.get(opts, :bases, [])

    %{
      base: fn @repo, @target ->
        position = :atomics.add_get(bases, 1, 1)
        Enum.at(read_bases, position - 1, {:ok, @base})
      end,
      commit: fn @repo, @head -> Keyword.get(opts, :commit, {:ok, %{head: @head, tree: @tree}}) end,
      read_ref: fn @repo, @ref ->
        position = :atomics.add_get(refs, 1, 1)
        Enum.at(read_refs, position - 1, :missing)
      end,
      claim: fn @intent ->
        send(owner, {:claim, @intent})
        Keyword.get(opts, :claim, :claimed)
      end,
      create_ref: fn @intent ->
        send(owner, {:create, @intent})
        Keyword.get(opts, :create, :accepted)
      end
    }
  end
end
