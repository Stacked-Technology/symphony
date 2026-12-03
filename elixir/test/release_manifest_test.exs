defmodule SymphonyElixir.ReleaseManifestTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.ReleaseManifest

  @base String.duplicate("a", 40)
  @commit String.duplicate("b", 40)
  @tree String.duplicate("c", 40)
  @digest String.duplicate("d", 64)
  @other String.duplicate("e", 64)
  @scope %{repository: "example/project", target: "release/v1.2"}
  @tasks [%{id: "one", commits: [@base, @commit]}, %{id: "two", commits: [@tree]}]
  @input Map.merge(@scope, %{
           source: %{commit: @commit, tree: @tree},
           tasks: @tasks,
           validations: ["run-1", "run-2"],
           artifacts: %{"web" => @digest, "api" => @other},
           previous: nil
         })

  test "identity is stable for unordered fields and changes for a different attestation" do
    reverse = @tasks |> Enum.map(&%{&1 | commits: Enum.reverse(&1.commits)}) |> Enum.reverse()
    assert {:ok, manifest} = ReleaseManifest.build(@input)

    assert {:ok, ^manifest} =
             ReleaseManifest.build(%{@input | tasks: reverse, validations: Enum.reverse(@input.validations)})

    for different <- [
          %{@input | artifacts: %{"api" => @digest}},
          %{@input | target: "release/v1.3"},
          put_in(@input, [:source, :tree], @commit),
          %{@input | previous: @digest},
          %{@input | validations: ["run-3"]},
          %{@input | tasks: [%{id: "different", commits: [@base, @commit]}]}
        ] do
      assert {:ok, changed} = ReleaseManifest.build(different)
      refute changed.id == manifest.id
    end
  end

  test "rejects malformed provenance including duplicates and missing evidence" do
    for bad <- [
          %{},
          %{@input | repository: "../other"},
          %{@input | target: "not a branch"},
          put_in(@input, [:source, :commit], @digest),
          %{@input | tasks: []},
          %{@input | tasks: [hd(@tasks), hd(@tasks)]},
          %{@input | tasks: [%{id: "one", commits: [@base, @base]}]},
          %{@input | tasks: [%{id: "one", commits: []}]},
          %{@input | validations: []},
          %{@input | validations: ["run-1", "run-1"]},
          %{@input | validations: ["path/not-valid"]},
          %{@input | artifacts: %{}},
          %{@input | artifacts: %{"web" => @base}},
          %{@input | previous: @base}
        ] do
      assert {:error, :invalid_manifest} = ReleaseManifest.build(bad)
    end
  end

  test "promotion requires a trusted record with a fresh exact manifest and artifact digest" do
    {:ok, manifest} = ReleaseManifest.build(@input)
    lookup = lookup([manifest])

    assert {:ok, %{manifest_id: id, source: %{commit: @commit, tree: @tree}, component: "web", digest: @digest}} =
             ReleaseManifest.authorize(@scope, :promote, manifest.id, "web", @digest, lookup)

    assert id == manifest.id

    for {scope, artifact, digest, read} <- [
          {@scope, "api", @digest, lookup},
          {@scope, "mobile", @digest, lookup},
          {@scope, "web", @base, lookup},
          {@scope, "web", @digest, lookup([])},
          {%{@scope | target: "main"}, "web", @digest, lookup},
          {@scope, "web", @digest, lookup([put_in(manifest, [:artifacts, "web"], @other)])}
        ] do
      assert {:error, :unverified_release_or_artifact} =
               ReleaseManifest.authorize(scope, :promote, manifest.id, artifact, digest, read)
    end

    assert {:error, :unverified_release_or_artifact} =
             ReleaseManifest.authorize(@scope, :promote, @base, "web", @digest, lookup)

    assert {:error, :unverified_release_or_artifact} =
             ReleaseManifest.authorize(nil, :promote, manifest.id, "web", @digest, lookup)
  end

  test "rollback only uses the exact previous known-good release for the same scope" do
    {:ok, old} = ReleaseManifest.build(@input)
    {:ok, current} = ReleaseManifest.build(%{@input | previous: old.id, artifacts: %{"web" => @other}})
    {:ok, unrelated} = ReleaseManifest.build(%{@input | target: "other", previous: old.id})
    records = [old, current, unrelated]
    lookup = lookup(records, current.id)

    assert {:ok, %{digest: @digest}} =
             ReleaseManifest.authorize(@scope, :rollback, old.id, "web", @digest, lookup)

    for invalid_current <- [nil, old.id, unrelated.id, @other] do
      assert {:error, :unverified_release_or_artifact} =
               ReleaseManifest.authorize(@scope, :rollback, old.id, "web", @digest, lookup(records, invalid_current))
    end

    assert {:error, :unverified_release_or_artifact} =
             ReleaseManifest.authorize(@scope, :unsupported, old.id, "web", @digest, lookup)

    assert {:error, :unverified_release_or_artifact} =
             ReleaseManifest.authorize(@scope, :rollback, old.id, "web", @other, lookup)
  end

  defp lookup(records, current \\ nil) do
    store = Map.new(records, &{&1.id, &1})

    fn
      {:current, "example/project", "release/v1.2"} when is_binary(current) -> {:ok, current}
      id -> Map.fetch(store, id)
    end
  end
end
