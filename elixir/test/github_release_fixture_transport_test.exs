defmodule SymphonyElixir.GitHub.ReleasePublisher.FixtureTransportTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.GitHub.ReleasePublisher
  alias SymphonyElixir.GitHub.ReleasePublisher.FixtureHTTP
  alias SymphonyElixir.GitHub.ReleasePublisher.FixtureTransport
  alias SymphonyElixir.ReleaseCoordinator

  @repo "example/synthetic"
  @target "fixture/target"
  @namespace "fixture/candidates"
  @base String.duplicate("a", 40)
  @head String.duplicate("b", 40)
  @tree String.duplicate("c", 40)
  @other String.duplicate("d", 40)
  @head_ref "#{@namespace}/#{@head}"
  @refs %{@target => @base, @head_ref => @head}
  @candidate %{repository: @repo, target: @target, base: @base, head: @head}
  @snapshot Map.put(@candidate, :tree, @tree)
  @actor 101
  @token "synthetic-fixture-token"
  @ruleset_actor 102
  @ruleset_token "synthetic-ruleset-token"
  @ruleset_id 730
  @root "/repos/#{@repo}"
  @base_path @root <> "/branches/fixture%2Ftarget"
  @head_path @root <> "/branches/fixture%2Fcandidates%2F#{@head}"
  @commit_path @root <> "/git/commits/#{@head}"
  @ruleset_path @root <> "/rulesets/#{@ruleset_id}"
  @pulls @root <> "/pulls"
  @list @pulls <> "?state=all&head=example%3Afixture%2Fcandidates%2F#{@head}&base=fixture%2Ftarget&per_page=100"
  @pr_url "https://github.com/#{@repo}/pull/80"
  @key "synthetic-admission"
  @receipt %{key: @key, candidate: @candidate, outcome: :passed, attempt: "fixture-attempt", evidence: "fixture-evidence"}
  @headers [{"content-type", "application/json; charset=utf-8"}]
  @post_event [:symphony_elixir, :github, :release_publisher, :post_attempt]

  wire_config = [
    token: @token,
    ruleset_token: @ruleset_token,
    ruleset_path: @ruleset_path,
    list: @list,
    pulls: @pulls,
    repo: @repo,
    actor: @actor,
    target: @target,
    base: @base,
    head_ref: @head_ref,
    head: @head,
    headers: @headers
  ]

  # Simulates GitHub at the Mint connection boundary. Every request still runs
  # through the concrete transport's framing, validation and deadline logic.
  defmodule Wire do
    @token wire_config[:token]
    @ruleset_token wire_config[:ruleset_token]
    @ruleset_path wire_config[:ruleset_path]
    @list wire_config[:list]
    @pulls wire_config[:pulls]
    @repo wire_config[:repo]
    @actor wire_config[:actor]
    @target wire_config[:target]
    @base wire_config[:base]
    @head_ref wire_config[:head_ref]
    @head wire_config[:head]
    @headers wire_config[:headers]

    @spec connect(pid(), atom(), String.t(), pos_integer(), keyword()) :: {:ok, pid()}
    def connect(fixture, scheme, host, port, opts) do
      Agent.update(fixture, &Map.update!(&1, :connections, fn calls -> [{scheme, host, port, opts} | calls] end))
      {:ok, fixture}
    end

    @type request_result :: {:ok, {reference(), list()}, reference()} | {:error, pid(), :closed}
    @spec request(pid(), String.t(), String.t(), list(), String.t() | nil) :: request_result()
    def request(fixture, method, path, headers, raw_body) do
      token = if path == @ruleset_path, do: @ruleset_token, else: @token

      assert Map.new(headers) ==
               Map.merge(
                 %{
                   "authorization" => "Bearer #{token}",
                   "accept" => "application/vnd.github+json",
                   "accept-encoding" => "identity",
                   "cache-control" => "no-store, no-cache",
                   "x-github-api-version" => "2022-11-28",
                   "user-agent" => "symphony-release-fixture",
                   "connection" => "close"
                 },
                 if(raw_body, do: %{"content-type" => "application/json"}, else: %{})
               )

      body = if raw_body, do: Jason.decode!(raw_body)

      reply =
        Agent.get_and_update(fixture, fn state ->
          route(%{state | requests: [{method, path, body} | state.requests]}, method, path, body)
        end)

      case reply do
        :send_failed ->
          {:error, fixture, :closed}

        reply ->
          ref = make_ref()
          {:ok, {ref, batches(ref, reply)}, ref}
      end
    end

    @spec recv({reference(), list()}, 0, non_neg_integer()) :: tuple()
    def recv({ref, [batch | rest]}, 0, timeout) do
      assert timeout > 0

      case batch do
        :lost ->
          {:error, {ref, []}, :closed, []}

        {delay, events} ->
          Process.sleep(delay)
          {:ok, {ref, rest}, events}

        events ->
          {:ok, {ref, rest}, events}
      end
    end

    @spec close(pid()) :: :ok
    def close(_fixture), do: :ok

    defp route(state, "GET", @list, nil), do: {Map.get(state.replies, @list, {:json, 200, state.prs}), state}
    defp route(state, "GET", path, nil), do: {Map.fetch!(state.replies, path), state}

    defp route(state, "POST", @pulls, body) do
      pr = %{
        "number" => 80,
        "state" => "open",
        "body" => body["body"],
        "user" => %{"id" => @actor},
        "base" => pr_ref(@target, @base),
        "head" => pr_ref(@head_ref, @head)
      }

      case state.post do
        :ok -> {{:json, 201, pr}, %{state | prs: [pr]}}
        :lost_after_creation -> {:lost, %{state | prs: [pr]}}
        :lost_before_creation -> {:lost, state}
        reply -> {reply, state}
      end
    end

    defp pr_ref(ref, sha), do: %{"ref" => ref, "sha" => sha, "repo" => %{"full_name" => @repo}}

    defp batches(ref, {:json, status, body}), do: batches(ref, {:raw, status, @headers, [Jason.encode!(body)]})

    defp batches(ref, {:raw, status, headers, chunks}) do
      [[{:status, ref, status}, {:headers, ref, headers}]] ++
        Enum.map(chunks, fn
          {delay, data} -> {delay, [{:data, ref, data}]}
          data -> [{:data, ref, data}]
        end) ++ [[{:done, ref}]]
    end

    defp batches(_ref, :lost), do: [:lost]
    defp batches(ref, :unexpected_frame), do: [[{:done, ref}]]
  end

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    ruleset = Path.join(__DIR__, "fixtures/github_release_publisher/locked_refs.json") |> File.read!() |> Jason.decode!()

    replies = %{
      @ruleset_path => {:json, 200, ruleset},
      @base_path => branch(@target, @base),
      @head_path => branch(@head_ref, @head),
      @commit_path => {:json, 200, %{"sha" => @head, "tree" => %{"sha" => @tree}}}
    }

    wire = start_supervised!({Agent, fn -> %{replies: replies, prs: [], requests: [], connections: [], post: :ok} end})

    opts = [
      snapshot: @snapshot,
      candidate_namespace: @namespace,
      actor_id: @actor,
      ruleset_id: @ruleset_id,
      credential_source: &fixture_credential/1
    ]

    assert {:ok, context} = FixtureTransport.new(opts)
    context = %{context | wire: {Wire, &Wire.connect(wire, &1, &2, &3, &4)}}

    publisher_opts = [
      repository: @repo,
      target: @target,
      candidate_namespace: @namespace,
      actor_id: @actor,
      journal: Path.join(tmp_dir, "publication.dets"),
      transport: {FixtureTransport, context}
    ]

    %{wire: wire, context: context, ruleset: ruleset, opts: opts, publisher_opts: publisher_opts}
  end

  test "public proof sends one exact release POST and yields the same evidence on retry", ctx do
    handler = {__MODULE__, self()}
    :ok = :telemetry.attach(handler, @post_event, &__MODULE__.capture_post/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    extra_rule = %{"type" => "pull_request", "parameters" => %{"required_approving_review_count" => 1}}
    reply(ctx, @ruleset_path, {:json, 200, Map.update!(ctx.ruleset, "rules", &[extra_rule | &1])})
    assert :ok = FixtureTransport.verify_fixture(ctx.context)
    coordinator = start_coordinator(ctx)
    assert publish(coordinator) == {:ok, @pr_url}
    assert publish(coordinator) == {:ok, @pr_url}
    assert_received {:post_attempt, %{count: 1}, %{}}
    refute_received {:post_attempt, _, _}

    assert [
             {"GET", @ruleset_path, nil},
             {"GET", @base_path, nil},
             {"GET", @head_path, nil},
             {"GET", @commit_path, nil},
             {"GET", @ruleset_path, nil},
             {"GET", @base_path, nil},
             {"GET", @head_path, nil},
             {"GET", @commit_path, nil},
             {"GET", @list, nil},
             {"POST", @pulls, body},
             {"GET", @base_path, nil},
             {"GET", @head_path, nil},
             {"GET", @commit_path, nil},
             {"GET", @ruleset_path, nil},
             {"GET", @base_path, nil},
             {"GET", @head_path, nil},
             {"GET", @commit_path, nil},
             {"GET", @list, nil}
           ] = requests(ctx)

    key = :crypto.hash(:sha256, :erlang.term_to_binary({:release_publication, @repo, @target, @base, @head, @tree})) |> Base.encode16(case: :lower)

    assert body == %{
             "base" => @target,
             "head" => @head_ref,
             "title" => "Release #{@head}",
             "body" => "Symphony release #{key}\n\nBase `#{@base}`\nHead `#{@head}`\nTree `#{@tree}`",
             "maintainer_can_modify" => false
           }

    for {scheme, host, port, opts} <- Agent.get(ctx.wire, & &1.connections) do
      assert {scheme, host, port} == {:https, "api.github.com", 443}
      assert opts[:hostname] == "api.github.com"
      assert opts[:protocols] == [:http1] and opts[:mode] == :passive
      assert opts[:transport_opts][:verify] == :verify_peer
      assert opts[:transport_opts][:timeout] in 1..3000
    end
  end

  test "a lost POST response reconciles after restart with one write", ctx do
    set(ctx, :post, :lost_after_creation)
    assert publish(start_coordinator(ctx)) == {:error, :unknown}
    stop_supervised!(ReleaseCoordinator)
    stop_supervised!(ReleasePublisher)
    assert publish(start_coordinator(ctx)) == {:ok, @pr_url}
    assert [{"POST", @pulls, _}] = posts(ctx)
  end

  test "retry holds if the current ruleset no longer proves immutability", ctx do
    coordinator = start_coordinator(ctx)
    assert publish(coordinator) == {:ok, @pr_url}

    reply(ctx, @ruleset_path, {:json, 200, Map.delete(ctx.ruleset, "bypass_actors")})
    assert publish(coordinator) == {:error, :unknown}
    assert List.last(requests(ctx)) == {"GET", @ruleset_path, nil}

    reply(ctx, @ruleset_path, {:json, 200, ctx.ruleset})
    assert publish(coordinator) == {:ok, @pr_url}
    assert [{"POST", @pulls, _}] = posts(ctx)
  end

  test "an ambiguous claim with no PR stays on hold across restart", ctx do
    set(ctx, :post, :lost_before_creation)
    assert publish(start_coordinator(ctx)) == {:error, :unknown}
    stop_supervised!(ReleaseCoordinator)
    stop_supervised!(ReleasePublisher)
    set(ctx, :post, :ok)
    assert publish(start_coordinator(ctx)) == {:error, :unknown}
    assert [{"POST", @pulls, _}] = posts(ctx)
  end

  test "a redirect or server failure on POST cannot dispatch another POST", ctx do
    for {response, name} <- [
          {{:raw, 307, [{"location", @pulls}], []}, "redirect"},
          {{:raw, 503, [], []}, "unavailable"},
          {:send_failed, "send-failed"}
        ] do
      set(ctx, :post, response)
      coordinator = start_coordinator(ctx, journal: name)
      assert publish(coordinator) == {:error, :unknown}
      assert publish(coordinator) == {:error, :unknown}
      stop_supervised!(ReleaseCoordinator)
      stop_supervised!(ReleasePublisher)
    end

    assert [{"POST", @pulls, _}, {"POST", @pulls, _}, {"POST", @pulls, _}] = posts(ctx)
  end

  test "stale base, stale head and mismatched evidence result in zero writes", ctx do
    coordinator = start_coordinator(ctx)
    reply(ctx, @base_path, branch(@target, @other))
    assert publish(coordinator) == {:error, :stale}
    reply(ctx, @base_path, branch(@target, @base))
    reply(ctx, @head_path, branch(@head_ref, @other))
    assert publish(coordinator) == {:error, :stale}
    reply(ctx, @head_path, branch(@head_ref, @head))
    stale_candidate = %{@candidate | base: @other}
    assert ReleaseCoordinator.publish(coordinator, @key, stale_candidate, @tree) == {:error, :validation_unconfirmed}
    assert ReleaseCoordinator.publish(coordinator, @key, @candidate, @other) == {:error, :candidate_mismatch}
    assert posts(ctx) == []
  end

  test "accepts GitHub's exact parameterless update restriction", ctx do
    rules = [%{"type" => "update"}, %{"type" => "deletion"}]
    reply(ctx, @ruleset_path, {:json, 200, %{ctx.ruleset | "rules" => rules}})

    assert :ok = FixtureTransport.verify_fixture(ctx.context)
    assert posts(ctx) == []
  end

  test "absent, ambiguous or bypassable immutable-ref proof prevents all writes", ctx do
    ruleset = ctx.ruleset
    assert :ok = FixtureTransport.verify_fixture(ctx.context)

    bypass_actor = %{"actor_type" => "RepositoryRole", "actor_id" => 5, "bypass_mode" => "always"}

    fetch_and_merge_rules = [
      %{"type" => "deletion"},
      %{"type" => "update", "parameters" => %{"update_allows_fetch_and_merge" => true}}
    ]

    for {unproven, reason} <- [
          {Map.delete(ruleset, "bypass_actors"), {:immutable_ref_proof_unavailable, :bypass_actors_not_reported}},
          {Map.put(ruleset, "bypass_actors", [bypass_actor]), {:immutable_ref_proof_mismatch, :bypass_actors_present}},
          {%{ruleset | "id" => @ruleset_id + 1}, :immutable_ref_proof_mismatch},
          {%{ruleset | "source" => "example/other"}, :immutable_ref_proof_mismatch},
          {%{ruleset | "source_type" => "Organization"}, :immutable_ref_proof_mismatch},
          {%{ruleset | "enforcement" => "evaluate"}, :immutable_ref_proof_mismatch},
          {put_in(ruleset, ["conditions", "ref_name", "include"], ["refs/heads/fixture/**"]), :immutable_ref_proof_mismatch},
          {put_in(ruleset, ["conditions", "ref_name", "exclude"], ["refs/heads/#{@target}"]), :immutable_ref_proof_mismatch},
          {%{ruleset | "rules" => [%{"type" => "deletion"}]}, :immutable_ref_proof_mismatch},
          {%{ruleset | "rules" => List.delete(ruleset["rules"], %{"type" => "deletion"})}, :immutable_ref_proof_mismatch},
          {%{ruleset | "rules" => ruleset["rules"] ++ [%{"type" => "update"}]}, :immutable_ref_proof_mismatch},
          {%{ruleset | "rules" => ruleset["rules"] ++ [false]}, :immutable_ref_proof_mismatch},
          {%{ruleset | "rules" => fetch_and_merge_rules}, :immutable_ref_proof_mismatch}
        ] do
      reply(ctx, @ruleset_path, {:json, 200, unproven})
      assert FixtureTransport.verify_fixture(ctx.context) == {:error, reason}

      assert FixtureTransport.with_frozen_refs(ctx.context, @repo, @refs, fn -> flunk("unproven callback") end) ==
               {:error, :unknown}
    end

    for status <- [403, 404] do
      reply(ctx, @ruleset_path, {:json, status, %{}})
      reason = {:immutable_ref_proof_unavailable, {:http_status, status}}
      assert FixtureTransport.verify_fixture(ctx.context) == {:error, reason}
    end

    assert publish(start_coordinator(ctx)) == {:error, :unknown}
    assert posts(ctx) == []
  end

  test "unavailable, mismatched or malformed identity stops before a network request", ctx do
    for {source, reason} <- [
          {fn _ -> {:error, "synthetic fixture token absent"} end, :identity_unavailable},
          {fn _ -> raise "synthetic credential provider failure" end, :identity_unavailable},
          {fn _ -> {:ok, @actor + 1, @token} end, :identity_mismatch},
          {fn _ -> {:ok, @actor, "invalid\r\nheader"} end, :identity_unavailable}
        ] do
      context = %{ctx.context | credential_source: source}
      assert FixtureTransport.verify_fixture(context) == {:error, reason}
      assert FixtureTransport.with_frozen_refs(context, @repo, @refs, fn -> flunk("unverified identity") end) == {:error, :unknown}
    end

    assert requests(ctx) == []
    assert Agent.get(ctx.wire, & &1.connections) == []
  end

  test "operator transport uses the same pinned fixture and one-shot publication scope", ctx do
    owner = self()
    body = ReleasePublisher.fixture_body(@snapshot, @head_ref)

    operator = fn method, path, data, budget ->
      send(owner, {:operator_request, method, path, data, budget})

      case {method, path, data} do
        {:get, @ruleset_path, nil} -> {:ok, 200, ctx.ruleset}
        {:get, @base_path, nil} -> raise "local CLI inaccessible"
        {:post, @pulls, ^body} -> {:ok, 201, %{}}
      end
    end

    opts = Keyword.merge(ctx.opts, credential_source: nil, operator_request: operator)
    assert {:ok, context} = FixtureTransport.new(opts)
    assert :ok = FixtureTransport.verify_fixture(context)
    assert_received {:operator_request, :get, @ruleset_path, nil, rules_budget}
    assert rules_budget in 1..4250

    assert FixtureTransport.request(context, :get, @base_path, nil) == {:error, :http_unavailable}
    assert_received {:operator_request, :get, @base_path, nil, read_budget}
    assert read_budget in 1..1250

    assert FixtureTransport.request(context, :post, @pulls, body) == {:error, :out_of_scope}

    assert FixtureTransport.with_frozen_refs(context, @repo, @refs, fn ->
             assert {:ok, 201, %{}} = FixtureTransport.request(context, :post, @pulls, body)
             assert FixtureTransport.request(context, :post, @pulls, body) == {:error, :out_of_scope}
             {:ok, @pr_url}
           end) == {:ok, @pr_url}

    assert_received {:operator_request, :get, @ruleset_path, nil, _}
    assert_received {:operator_request, :post, @pulls, ^body, post_budget}
    assert post_budget in 1..4250
    refute_received {:operator_request, _, _, _, _}
  end

  test "ruleset readback requires a separate already-authorized identity", ctx do
    for {credential, reason} <- [
          {{:error, :missing}, :ruleset_identity_unavailable},
          {{:ok, @actor, @ruleset_token}, :publishing_identity_cannot_prove_ruleset},
          {{:ok, @ruleset_actor, @token}, :publishing_identity_cannot_prove_ruleset}
        ] do
      source = fn
        :ruleset_readback -> credential
        :publication -> fixture_credential(:publication)
      end

      context = %{ctx.context | credential_source: source}
      assert FixtureTransport.verify_fixture(context) == {:error, {:immutable_ref_proof_unavailable, reason}}
      assert FixtureTransport.with_frozen_refs(context, @repo, @refs, fn -> flunk("unverified ruleset identity") end) == {:error, :unknown}
    end

    assert requests(ctx) == []
  end

  test "routes and POST evidence are exact and scoped to one synchronous callback", ctx do
    context = ctx.context
    body = ReleasePublisher.fixture_body(@snapshot, @head_ref)

    for {method, path, payload} <- [
          {:get, @root <> "/issues", nil},
          {:get, @root <> "/git/commits/#{@other}", nil},
          {:get, @root <> "/branches/fixture%2ftarget", nil},
          {:get, @list <> "&page=2", nil},
          {:get, @ruleset_path, nil},
          {:get, "https://api.github.com" <> @base_path, nil},
          {:get, "//api.github.com" <> @base_path, nil},
          {:get, "/repos/example/other/branches/fixture%2Ftarget", nil},
          {:get, @base_path, %{}},
          {:patch, @pulls, body},
          {:post, @pulls, body}
        ] do
      assert FixtureTransport.request(context, method, path, payload) == {:error, :out_of_scope}
    end

    assert FixtureTransport.with_frozen_refs(context, @repo, Map.put(@refs, @target, @other), fn -> flunk("wrong expected base") end) == {:error, :unknown}
    assert requests(ctx) == []
    owner = self()

    assert FixtureTransport.with_frozen_refs(context, @repo, @refs, fn ->
             assert self() == owner
             assert FixtureTransport.with_frozen_refs(context, @repo, @refs, fn -> flunk("nested callback") end) == {:error, :unknown}
             assert FixtureTransport.request(context, :post, @pulls, Map.put(body, "draft", true)) == {:error, :out_of_scope}
             assert FixtureTransport.request(context, :post, @pulls, %{body | "body" => "other evidence"}) == {:error, :out_of_scope}
             other_process = Task.async(fn -> FixtureTransport.request(context, :post, @pulls, body) end)
             assert Task.await(other_process) == {:error, :out_of_scope}
             assert {:ok, 201, _} = FixtureTransport.request(context, :post, @pulls, body)
             assert FixtureTransport.request(context, :post, @pulls, body) == {:error, :out_of_scope}
             {:ok, @pr_url}
           end) == {:ok, @pr_url}

    assert FixtureTransport.request(context, :post, @pulls, body) == {:error, :out_of_scope}
    assert [{"GET", @ruleset_path, nil}, {"POST", @pulls, ^body}] = requests(ctx)
  end

  test "incomplete, malformed, compressed and oversized responses fail closed", ctx do
    for {reply, reason} <- [
          {{:raw, 200, [{"link", "<#{@list}&page=2>; rel=\"next\""} | @headers], ["[]"]}, :invalid_response_headers},
          {{:raw, 200, [{"content-encoding", "gzip"} | @headers], ["[]"]}, :invalid_response_headers},
          {{:raw, 200, [{"content-type", "text/html"}], ["[]"]}, :invalid_response_headers},
          {{:raw, 200, @headers, ["["]}, :invalid_response_json},
          {{:raw, 200, @headers, ["null"]}, :invalid_response_json},
          {{:raw, 200, @headers, ["{\"refs\":{\"name\":1,\"name\":2}}"]}, :invalid_response_json},
          {{:raw, 200, @headers, [String.duplicate("[", 34) <> "0" <> String.duplicate("]", 34)]}, :invalid_response_json},
          {{:raw, 200, @headers, List.duplicate(String.duplicate(" ", 100_000), 3)}, :response_too_large},
          {{:raw, 301, [{"location", @base_path}], []}, {:http_status, 301}},
          {:unexpected_frame, :invalid_http_response},
          {:lost, :http_unavailable}
        ] do
      reply(ctx, @list, reply)
      assert FixtureTransport.request(ctx.context, :get, @list, nil) == {:error, reason}
    end

    assert publish(start_coordinator(ctx)) == {:error, :unknown}
    assert posts(ctx) == []
  end

  test "connect failures and exceptions return sanitized errors without dispatch", ctx do
    for connect <- [fn _, _, _, _ -> {:error, :certificate_failure} end, fn _, _, _, _ -> raise "synthetic connect failure" end] do
      context = %{ctx.context | wire: {Wire, connect}}
      assert FixtureTransport.request(context, :get, @list, nil) == {:error, :http_unavailable}
    end

    assert requests(ctx) == []
  end

  test "the HTTP layer rejects expired or oversized outgoing requests before connecting" do
    wire = {Wire, fn _, _, _, _ -> flunk("invalid request reached connect") end}
    now = System.monotonic_time(:millisecond)
    assert FixtureHTTP.request(wire, :get, @list, nil, @token, now) == {:error, :deadline}
    oversized = %{"body" => String.duplicate("x", 262_145)}
    assert FixtureHTTP.request(wire, :post, @pulls, oversized, @token, now + 3_000) == {:error, :invalid_request_json}
  end

  test "an expired TLS connect cannot dispatch the POST", ctx do
    {http, open} = ctx.context.wire

    delayed_connect = fn scheme, host, port, opts ->
      Process.sleep(opts[:transport_opts][:timeout])
      open.(scheme, host, port, opts)
    end

    deadline = System.monotonic_time(:millisecond) + 100
    assert FixtureHTTP.request({http, delayed_connect}, :post, @pulls, %{}, @token, deadline) == {:error, :deadline}
    assert requests(ctx) == []
  end

  test "an expired telemetry callback cannot dispatch the POST", ctx do
    handler = {__MODULE__, self()}
    deadline = System.monotonic_time(:millisecond) + 250
    :ok = :telemetry.attach(handler, @post_event, &__MODULE__.hold_post/4, deadline)
    on_exit(fn -> :telemetry.detach(handler) end)

    assert FixtureHTTP.request(ctx.context.wire, :post, @pulls, %{}, @token, deadline) == {:error, :deadline}
    assert_received :post_handler_started
    assert requests(ctx) == []
  end

  test "an expired publication scope cannot dispatch the POST", ctx do
    body = ReleasePublisher.fixture_body(@snapshot, @head_ref)

    assert FixtureTransport.with_frozen_refs(ctx.context, @repo, @refs, fn ->
             Process.sleep(3_000)
             FixtureTransport.request(ctx.context, :post, @pulls, body)
           end) == {:error, :deadline}

    assert [{"GET", @ruleset_path, nil}] = requests(ctx)
  end

  test "an absolute deadline covers the credential source and a dribbling body", ctx do
    context = %{ctx.context | credential_source: fn _ -> Process.sleep(:infinity) end}
    assert FixtureTransport.request(context, :get, @base_path, nil) == {:error, :deadline}
    assert requests(ctx) == []

    reply(ctx, @list, {:raw, 200, @headers, [{220, "["}, {220, " "}, {220, "]"}]})
    assert FixtureTransport.request(ctx.context, :get, @list, nil) == {:error, :deadline}
    assert [{"GET", @list, nil}] = requests(ctx)
  end

  test "construction requires a fixed repository, snapshot, ruleset and identity", ctx do
    for opts <- [
          Keyword.delete(ctx.opts, :ruleset_id),
          Keyword.delete(ctx.opts, :credential_source),
          Keyword.put(ctx.opts, :actor_id, 0),
          Keyword.put(ctx.opts, :candidate_namespace, "fixture"),
          Keyword.put(ctx.opts, :snapshot, %{@snapshot | repository: "example/.."}),
          Keyword.put(ctx.opts, :snapshot, %{@snapshot | head: "short"})
        ] do
      assert {:error, :invalid_fixture_options} = FixtureTransport.new(opts)
    end
  end

  defp start_coordinator(ctx, opts \\ []) do
    publisher_opts =
      case opts[:journal] do
        nil -> ctx.publisher_opts
        name -> Keyword.update!(ctx.publisher_opts, :journal, &Path.join(Path.dirname(&1), name))
      end

    publisher = start_supervised!({ReleasePublisher, publisher_opts})

    coordinator_opts = [
      repository: @repo,
      target: @target,
      read_validation: fn @key -> {:passed, @receipt} end,
      publisher: {ReleasePublisher, publisher}
    ]

    start_supervised!({ReleaseCoordinator, coordinator_opts})
  end

  defp publish(coordinator), do: ReleaseCoordinator.publish(coordinator, @key, @candidate, @tree)
  defp fixture_credential(:publication), do: {:ok, @actor, @token}
  defp fixture_credential(:ruleset_readback), do: {:ok, @ruleset_actor, @ruleset_token}
  defp branch(ref, sha), do: {:json, 200, %{"name" => ref, "commit" => %{"sha" => sha}, "protected" => true}}
  defp set(ctx, key, value), do: Agent.update(ctx.wire, &Map.replace!(&1, key, value))
  defp reply(ctx, path, value), do: Agent.update(ctx.wire, &put_in(&1, [:replies, path], value))
  defp requests(ctx), do: ctx.wire |> Agent.get(& &1.requests) |> Enum.reverse()
  defp posts(ctx), do: Enum.filter(requests(ctx), &match?({"POST", _, _}, &1))

  @spec capture_post(list(), map(), map(), pid()) :: term()
  def capture_post(@post_event, measures, metadata, pid), do: send(pid, {:post_attempt, measures, metadata})

  @spec hold_post(list(), map(), map(), integer()) :: :ok
  def hold_post(@post_event, _measures, _metadata, deadline) do
    send(self(), :post_handler_started)
    Process.sleep(max(deadline - System.monotonic_time(:millisecond), 0) + 1)
  end
end
