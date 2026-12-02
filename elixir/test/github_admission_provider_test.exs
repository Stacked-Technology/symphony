defmodule SymphonyElixir.GitHub.AdmissionProviderTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.GitHub.AdmissionProvider

  @repo "/repos/demo/delivery"
  @workflows @repo <> "/actions/workflows/42"
  @run @repo <> "/actions/runs/201"
  @jobs @run <> "/attempts/1/jobs?per_page=100"
  @head String.duplicate("a", 40)
  @base String.duplicate("b", 40)
  @workflow_sha String.duplicate("c", 40)
  @key String.duplicate("d", 64)
  @candidate %{repository: "demo/delivery", target: "main", head: @head, base: @base}
  @title "Symphony #{@key} #{@head} #{@base}"
  @runs @workflows <> "/runs?branch=trusted-workflows&event=workflow_dispatch&per_page=100"

  defmodule FixtureTransport do
    @behaviour AdmissionProvider.Transport

    @impl true
    def request(method, path, body) do
      send(self(), {:rest, method, path, body})
      Process.get(:github_fixture, %{}) |> Map.get({method, path}, {:error, :unexpected_request})
    end
  end

  setup do
    old = Application.get_env(:symphony_elixir, :github_admission)
    on_exit(fn -> restore(old) end)
    put_config(%{"validation" => "ubuntu-24.04"})
    put_get(@repo <> "/branches/main", branch("main", @base))
    put_get(@repo <> "/branches/trusted-workflows", branch("trusted-workflows", @workflow_sha))
    put_get(@repo <> "/commits/#{@head}/pulls?per_page=100", [pr()])
    put_get(@repo <> "/pulls/17", pr())
    :ok
  end

  test "dispatch only uses the audited independent workflow ref and exact qualified inputs" do
    put(:post, @workflows <> "/dispatches", {:ok, 200, %{"workflow_run_id" => 201}})
    assert AdmissionProvider.qualify(@candidate) == :ready
    assert AdmissionProvider.dispatch(@key, @candidate) == {:accepted, "201/1"}

    assert_received {:rest, :post, @workflows <> "/dispatches",
                     %{
                       "ref" => "trusted-workflows",
                       "inputs" => %{
                         "intent" => @key,
                         "pull_request" => "17",
                         "expected_head" => @head,
                         "expected_base" => @base
                       }
                     }}

    refute_received {:rest, :post, _, _}
  end

  test "foreign, stale, draft and ambiguous PR candidates do not dispatch" do
    path = @repo <> "/commits/#{@head}/pulls?per_page=100"
    fork = put_in(pr(), ["head", "repo", "full_name"], "fork/other")

    for prs <- [[], [fork], [Map.put(pr(), "draft", true)], [pr(), Map.put(pr(), "number", 18)]] do
      put_get(path, prs)
      assert AdmissionProvider.dispatch(@key, @candidate) == :unknown
      refute_received {:rest, :post, _, _}
    end

    put_get(path, [pr()])
    put_get(@repo <> "/pulls/17", [])
    assert AdmissionProvider.qualify(@candidate) == :unknown
    refute_received {:rest, :post, _, _}

    put_get(@repo <> "/pulls/17", put_in(pr(), ["head", "sha"], @workflow_sha))
    assert AdmissionProvider.qualify(@candidate) == :unknown
    assert AdmissionProvider.dispatch(@key, @candidate) == :unknown
    refute_received {:rest, :post, _, _}

    put_get(@repo <> "/branches/main", branch("main", @workflow_sha))
    assert AdmissionProvider.qualify(@candidate) == :stale
    assert AdmissionProvider.dispatch(@key, @candidate) == :unknown
    refute_received {:rest, :post, _, _}
  end

  test "a changed trusted workflow, unsafe job label, missing configuration and transport error fail closed" do
    put_get(@repo <> "/branches/trusted-workflows", branch("trusted-workflows", @head))
    assert AdmissionProvider.qualify(@candidate) == :rejected
    put(:get, @repo <> "/branches/trusted-workflows", {:error, :timeout})
    assert AdmissionProvider.qualify(@candidate) == :unknown

    for jobs <- [%{}, %{"validation" => "self-hosted"}] do
      put_config(jobs)
      assert AdmissionProvider.qualify(@candidate) == :rejected
      assert AdmissionProvider.dispatch(@key, @candidate) == :unknown
    end

    refute_received {:rest, :post, _, _}
    assert AdmissionProvider.qualify(%{@candidate | repository: "elsewhere/repo"}) == :rejected
  end

  test "a lost or legacy ACK cannot prove absent dispatch and is not resent by observation" do
    for response <- [{:error, :timeout}, {:ok, 204, nil}] do
      put(:post, @workflows <> "/dispatches", response)
      assert AdmissionProvider.dispatch(@key, @candidate) == :unknown
      assert_received {:rest, :post, @workflows <> "/dispatches", _}
      put_get(@runs, %{"total_count" => 0, "workflow_runs" => []})
      assert AdmissionProvider.observe(@key, @candidate) == :unknown
      refute_received {:rest, :post, _, _}
    end

    set_run(%{"status" => "in_progress"})
    assert AdmissionProvider.observe(@key, @candidate) == {:running, "201/1"}
    refute_received {:rest, :post, _, _}
  end

  test "only exact attempt-one run evidence and successful required hosted jobs produce a passing receipt" do
    set_run(%{})
    put_get(@jobs, %{"total_count" => 1, "jobs" => [job()]})

    assert {:finished, %{key: @key, candidate: @candidate, attempt: "201/1", outcome: :passed, evidence: evidence}} =
             AdmissionProvider.observe(@key, @candidate)

    assert evidence == @run <> "/attempts/1"
    refute_received {:rest, :post, _, _}
  end

  test "correlation mismatches and non-unique/truncated histories do not attest success" do
    for wrong <- [
          %{"run_attempt" => 2},
          %{"head_sha" => @head},
          %{"actor" => %{"id" => 33}},
          %{"triggering_actor" => %{"id" => 33}},
          %{"head_repository" => %{"full_name" => "elsewhere/repo"}},
          %{"workflow_id" => 41}
        ] do
      set_run(wrong)
      assert AdmissionProvider.observe(@key, @candidate) == :unknown
    end

    assert AdmissionProvider.observe("fake-key", @candidate) == :unknown
    put_get(@runs, %{"total_count" => 2, "workflow_runs" => [run(), Map.put(run(), "id", 202)]})
    assert AdmissionProvider.observe(@key, @candidate) == :unknown

    put_get(@runs, %{"total_count" => 101, "workflow_runs" => [run()]})
    assert AdmissionProvider.observe(@key, @candidate) == :unknown
  end

  test "a skipped, wrong-runner, wrong-label or duplicate required job cannot pass" do
    set_run(%{})

    for jobs <- [
          [Map.put(job(), "conclusion", "skipped")],
          [Map.put(job(), "runner_id", 0)],
          [Map.put(job(), "runner_group_id", 8)],
          [Map.put(job(), "runner_name", "private-ubuntu")],
          [Map.put(job(), "runner_name", "GitHub Actions ")],
          [Map.put(job(), "labels", ["self-hosted", "ubuntu-24.04"])],
          [job(), job()],
          [Map.put(job(), "run_id", 211)]
        ] do
      put_get(@jobs, %{"total_count" => length(jobs), "jobs" => jobs})
      assert AdmissionProvider.observe(@key, @candidate) == :unknown
    end

    put_get(@jobs, %{"total_count" => 200, "jobs" => [job()]})
    assert AdmissionProvider.observe(@key, @candidate) == :unknown
  end

  test "a stale base after an authenticated success permits only a failed result; outcomes stay attempt-bound" do
    set_run(%{})
    put_get(@jobs, %{"total_count" => 1, "jobs" => [job()]})
    put_get(@repo <> "/branches/main", branch("main", @head))
    assert {:finished, %{outcome: :failed, attempt: "201/1"}} = AdmissionProvider.observe(@key, @candidate)

    set_run(%{"conclusion" => "failure"})
    assert {:finished, %{outcome: :failed, attempt: "201/1"}} = AdmissionProvider.observe(@key, @candidate)
    set_run(%{"conclusion" => "skipped"})
    assert AdmissionProvider.observe(@key, @candidate) == :unknown
  end

  test "ambiguous current qualification or malformed authenticated run cannot mint success" do
    set_run(%{})
    put_get(@jobs, %{"total_count" => 1, "jobs" => [job()]})
    put(:get, @repo <> "/branches/main", {:error, :timeout})
    assert AdmissionProvider.observe(@key, @candidate) == :unknown
    put_get(@run, [])
    assert AdmissionProvider.observe(@key, @candidate) == :unknown
  end

  test "malformed nested PR, branch and run fields hold without dispatch or evidence" do
    path = @repo <> "/commits/#{@head}/pulls?per_page=100"

    for malformed <- [
          Map.put(pr(), "head", "not an object"),
          Map.put(pr(), "base", [{"sha", @base}]),
          put_in(pr(), ["head", "repo"], "demo/delivery")
        ] do
      put_get(path, [pr(), malformed])
      assert AdmissionProvider.qualify(@candidate) == :unknown
      put_get(path, [pr()])
      put_get(@repo <> "/pulls/17", malformed)
      assert AdmissionProvider.dispatch(@key, @candidate) == :unknown
    end

    put_get(@repo <> "/pulls/17", pr())
    put_get(@repo <> "/branches/main", branch("main", [@base]))
    assert AdmissionProvider.qualify(@candidate) == :unknown
    put_get(@repo <> "/branches/main", branch("main", @base))
    put_get(@repo <> "/branches/trusted-workflows", %{"name" => "trusted-workflows", "commit" => "malformed"})
    assert AdmissionProvider.qualify(@candidate) == :unknown

    for malformed <- [
          %{"actor" => "12"},
          %{"triggering_actor" => [{"id", 12}]},
          %{"repository" => ["demo/delivery"]},
          %{"head_repository" => "demo/delivery"}
        ] do
      set_run(malformed)
      assert AdmissionProvider.observe(@key, @candidate) == :unknown
    end

    refute_received {:rest, :post, _, _}
  end

  defp put_config(jobs) do
    Application.put_env(:symphony_elixir, :github_admission, %{
      "demo/delivery" => %{
        transport: FixtureTransport,
        workflow_id: 42,
        workflow_branch: "trusted-workflows",
        workflow_sha: @workflow_sha,
        actor_id: 12,
        jobs: jobs
      }
    })
  end

  defp restore(nil), do: Application.delete_env(:symphony_elixir, :github_admission)
  defp restore(old), do: Application.put_env(:symphony_elixir, :github_admission, old)

  defp branch(name, sha), do: %{"name" => name, "protected" => true, "commit" => %{"sha" => sha}}

  defp pr do
    %{
      "number" => 17,
      "state" => "open",
      "draft" => false,
      "base" => %{"repo" => %{"full_name" => "demo/delivery"}, "sha" => @base, "ref" => "main"},
      "head" => %{"repo" => %{"full_name" => "demo/delivery"}, "sha" => @head}
    }
  end

  defp run do
    %{
      "id" => 201,
      "run_attempt" => 1,
      "workflow_id" => 42,
      "event" => "workflow_dispatch",
      "display_title" => @title,
      "head_sha" => @workflow_sha,
      "head_branch" => "trusted-workflows",
      "repository" => %{"full_name" => "demo/delivery"},
      "head_repository" => %{"full_name" => "demo/delivery"},
      "actor" => %{"id" => 12},
      "triggering_actor" => %{"id" => 12},
      "status" => "completed",
      "conclusion" => "success"
    }
  end

  defp job do
    %{
      "name" => "validation",
      "status" => "completed",
      "conclusion" => "success",
      "labels" => ["ubuntu-24.04"],
      "runner_id" => 1,
      "runner_group_id" => 0,
      "runner_name" => "GitHub Actions 2",
      "run_id" => 201,
      "head_sha" => @workflow_sha
    }
  end

  defp set_run(overrides) do
    put_get(@runs, %{"total_count" => 1, "workflow_runs" => [run()]})
    put_get(@run, Map.merge(run(), overrides))
  end

  defp put_get(path, data), do: put(:get, path, {:ok, 200, data})
  defp put(method, path, data), do: Process.put(:github_fixture, Map.put(Process.get(:github_fixture, %{}), {method, path}, data))
end
