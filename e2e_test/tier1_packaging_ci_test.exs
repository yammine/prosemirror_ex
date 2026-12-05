defmodule ProsemirrorEx.E2E.Tier1PackagingCiTest do
  use ExUnit.Case, async: true

  Code.require_file("e2e_helper.exs", __DIR__)

  alias ProsemirrorEx.Authority
  alias ProsemirrorEx.Authority.Server
  alias ProsemirrorEx.E2EHelper
  alias ProsemirrorEx.Model.{Fragment, Node, Schema, Slice}
  alias ProsemirrorEx.Schema.{Basic, List}
  alias ProsemirrorEx.Transform.{Mapping, ReplaceStep, Step, StepMap, StepRegistry, Transform}

  @moduletag :e2e
  @moduletag :tier1
  @moduletag :m2

  defp repo_root, do: Path.expand("..", __DIR__)

  defp dep_name(dep_tuple), do: elem(dep_tuple, 0)

  defp dep_opts(dep_tuple) do
    case Tuple.to_list(dep_tuple) do
      [_name, _req, opts] when is_list(opts) -> opts
      [_name, opts] when is_list(opts) -> opts
      _ -> []
    end
  end

  defp required_runtime_dep?(dep_tuple) do
    opts = dep_opts(dep_tuple)
    only = Keyword.get(opts, :only)
    optional = Keyword.get(opts, :optional, false)
    runtime = Keyword.get(opts, :runtime, true)

    prod_included = is_nil(only) or (is_list(only) and :prod in only) or only == :prod
    prod_included and not optional and runtime != false
  end

  test "R1.1: mix.exs requires Elixir ~> 1.18, declares zero required runtime deps, and marks ecosystem deps optional" do
    assert Mix.Project.config()[:elixir] == "~> 1.18"
    deps = Mix.Project.config()[:deps]
    assert is_list(deps)

    required_runtime =
      deps
      |> Enum.filter(&required_runtime_dep?/1)
      |> Enum.map(&dep_name/1)

    assert required_runtime == []

    deps_by_name = Map.new(deps, &{dep_name(&1), dep_opts(&1)})

    # Only optional external ecosystem integrations exist outside dev/test (no JSON Hex dep)
    prod_eligible =
      deps
      |> Enum.filter(fn dep ->
        only = Keyword.get(dep_opts(dep), :only)
        is_nil(only) or only == :prod or (is_list(only) and :prod in only)
      end)
      |> Enum.map(&dep_name/1)
      |> Enum.sort()

    assert prod_eligible == [:ecto, :phoenix_pubsub, :telemetry]

    for optional_dep <- [:ecto, :phoenix_pubsub, :telemetry] do
      assert Map.has_key?(deps_by_name, optional_dep),
             "Expected #{inspect(optional_dep)} to be declared in mix.exs deps"

      assert Keyword.get(deps_by_name[optional_dep], :optional, false) == true,
             "Expected #{inspect(optional_dep)} to have optional: true"
    end

    # Dev/test tools must never be required at runtime in prod
    for dev_tool <- [:stream_data, :ex_doc, :credo, :dialyxir, :benchee] do
      if Map.has_key?(deps_by_name, dev_tool) do
        only = Keyword.get(deps_by_name[dev_tool], :only)
        assert only == :dev or only == :test or (is_list(only) and :prod not in only)
      end
    end

    assert ProsemirrorEx.MixProject.application()[:extra_applications] == [:logger]
    assert match?({:ok, _}, Application.ensure_all_started(:prosemirror_ex))
  end

  test "R1.3: core Model, Transform, and Schema public APIs preserve v0.4.0 signatures and contracts" do
    assert is_list(Basic.nodes())
    assert is_list(Basic.marks())
    assert is_map(Basic.node_specs())
    assert is_map(Basic.mark_specs())
    assert %Schema{} = Basic.schema()

    assert is_map(List.ordered_list())
    assert is_map(List.bullet_list())
    assert is_map(List.list_item())
    assert length(List.nodes("paragraph block*", "block")) == 3

    schema =
      Schema.new(%{
        "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
        "marks" => Basic.marks()
      })

    em = Schema.mark(schema, "em")

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hello")])
      ])

    assert :ok == Node.check(doc)
    json = Node.to_json(doc)
    assert Node.eq(doc, Node.from_json(schema, json))
    assert Node.text_content(doc) == "hello"
    assert Node.text_between(doc, 0, doc.content.size, "\n") == "hello"
    assert Node.resolve(doc, 1).pos == 1

    tr =
      Transform.new(doc)
      |> Transform.insert(6, Schema.text(schema, " world"))
      |> Transform.add_mark(1, 6, em)

    assert Node.eq(Transform.before(tr), doc)
    assert Transform.doc_changed?(tr)
    assert length(Transform.steps(tr)) == 2
    assert length(Transform.docs(tr)) == 2

    mapping = Mapping.new() |> Mapping.append_map(StepMap.new([1, 0, 2]))
    assert length(Mapping.maps(mapping)) == 1
    assert Mapping.map(mapping, 2, 1) == 4

    assert StepRegistry.ensure_registered() == :ok
  end

  test "R1.3: Authority and Authority.Server preserve v0.4.0 default options and return shapes" do
    schema = E2EHelper.basic_schema()

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "compat")])
      ])

    s1 = ReplaceStep.new(7, 7, Slice.new(Fragment.from(Schema.text(schema, "!")), 0, 0))
    s1_json = Step.to_json(s1)

    auth0 = Authority.new(schema, doc)
    assert Authority.version(auth0) == 0
    assert Authority.first_version(auth0) == 0
    assert Node.eq(Authority.doc(auth0), doc)

    assert {:ok, auth1} = Authority.receive_steps(auth0, "c1", 0, [s1])
    assert {:error, :version_mismatch} = Authority.receive_steps(auth1, "c2", 0, [s1])
    assert {:ok, [^s1], ["c1"]} = Authority.steps_since(auth1, 0)

    server = start_supervised!({Server, schema: schema, doc: doc})
    assert :ok = Server.subscribe(server)
    assert {:ok, 1} = Server.receive_steps(server, "c1", 0, [s1_json])

    assert_receive {:authority_update, %{version: 1, steps: [^s1_json], client_ids: ["c1"]}}, 500
    assert {:error, :version_mismatch} = Server.receive_steps(server, "c2", 0, [s1_json])

    assert {doc_json, 1} = Server.get_doc(server)
    assert is_map(doc_json)
    assert Server.get_version(server) == 1
    assert Server.first_version(server) == 0
    assert {:ok, [^s1_json], ["c1"]} = Server.steps_since(server, 0)
    assert :ok = Server.unsubscribe(server)
  end

  @tag :m1_fix
  test "R3.1: CI workflow includes format, warnings-as-errors, test, credo, dialyzer, and Node.js conformance" do
    ci_path = Path.join(repo_root(), ".github/workflows/ci.yml")
    assert File.exists?(ci_path)
    ci = File.read!(ci_path)

    assert ci =~ "mix format --check-formatted"
    assert ci =~ "mix compile --warnings-as-errors"
    assert ci =~ "mix test"
    assert ci =~ "mix credo"
    assert ci =~ "mix dialyzer"
    assert ci =~ ~r/conformance|node/i

    deps_by_name = Map.new(Mix.Project.config()[:deps], &{dep_name(&1), dep_opts(&1)})

    for tool <- [:credo, :dialyxir] do
      assert Map.has_key?(deps_by_name, tool),
             "Expected #{inspect(tool)} to be declared in mix.exs deps"

      opts = deps_by_name[tool]
      only = Keyword.get(opts, :only)
      assert only == :dev or only == :test or (is_list(only) and :prod not in only)
      assert Keyword.get(opts, :runtime, true) == false
    end
  end

  @tag :m1_fix
  test "R3.1: test/conformance/ exists and JS ProseMirror conformance runner exits 0 under Node.js" do
    conformance_dir = Path.join(repo_root(), "test/conformance")
    assert File.dir?(conformance_dir)

    scripts = Path.wildcard(Path.join(conformance_dir, "**/*.{js,mjs,cjs,exs}"))
    assert scripts != []
    assert System.find_executable("node") != nil

    pkg_json = Path.join(conformance_dir, "package.json")

    {output, status} =
      cond do
        File.exists?(pkg_json) and
            ProsemirrorEx.JSON.decode!(File.read!(pkg_json))["scripts"]["test"] != nil ->
          System.cmd("npm", ["test"], cd: conformance_dir, stderr_to_stdout: true)

        Enum.any?(
          scripts,
          &(Path.basename(&1) in ["run.js", "run.mjs", "runner.js", "runner.mjs"])
        ) ->
          runner =
            Enum.find(
              scripts,
              &(Path.basename(&1) in ["run.js", "run.mjs", "runner.js", "runner.mjs"])
            )

          System.cmd("node", [runner], cd: repo_root(), stderr_to_stdout: true)

        true ->
          runner = Enum.find(scripts, &(Path.extname(&1) in [".js", ".mjs", ".cjs"]))
          assert runner != nil
          System.cmd("node", [runner], cd: repo_root(), stderr_to_stdout: true)
      end

    assert status == 0, "Expected Node.js conformance suite to exit 0, got:\n#{output}"
  end

  @tag :m5
  test "R4.7: guides/ ExDoc guides (including OT vs. Yjs/CRDT) exist and are wired into docs()[:extras]" do
    guides_dir = Path.join(repo_root(), "guides")
    assert File.dir?(guides_dir)

    guide_files = Path.wildcard(Path.join(guides_dir, "**/*.md"))
    assert guide_files != []

    all_guides_text = Enum.map_join(guide_files, "\n", &File.read!/1)
    assert all_guides_text =~ ~r/\bOT\b|operational transformation/i
    assert all_guides_text =~ ~r/\bCRDT\b|\bYjs\b/i

    extras =
      Mix.Project.config()[:docs][:extras]
      |> Enum.map(fn
        {path, _opts} when is_binary(path) -> path
        path when is_binary(path) -> path
      end)

    assert "README.md" in extras

    for guide_path <- guide_files do
      rel = Path.relative_to(guide_path, repo_root())
      assert rel in extras, "Expected guide #{rel} to be listed in docs()[:extras]"
    end
  end

  @tag :m5
  test "R5.7: bench/ Benchee scripts exist, :benchee is dev/test-only, and scripts reference Benchee.run" do
    bench_dir = Path.join(repo_root(), "bench")
    assert File.dir?(bench_dir)

    bench_files = Path.wildcard(Path.join(bench_dir, "**/*.exs"))
    assert bench_files != []

    deps_by_name = Map.new(Mix.Project.config()[:deps], &{dep_name(&1), dep_opts(&1)})
    assert Map.has_key?(deps_by_name, :benchee)
    only = Keyword.get(deps_by_name[:benchee], :only)
    assert only == :dev or only == :test or (is_list(only) and :prod not in only)
    assert Code.ensure_loaded?(Benchee)

    contents = Enum.map_join(bench_files, "\n", &File.read!/1)
    assert contents =~ "Benchee.run"
    assert contents =~ ~r/Transform|Mapping|Authority/
  end

  @tag :m5
  test "R5.8: mix.exs version, docs source_ref, CHANGELOG.md, README.md, and groups_for_modules match v0.5.0" do
    config = Mix.Project.config()
    assert config[:version] == "0.5.0"
    assert config[:docs][:source_ref] == "v0.5.0"

    changelog_path = Path.join(repo_root(), "CHANGELOG.md")
    assert File.exists?(changelog_path)
    assert File.read!(changelog_path) =~ "0.5.0"

    readme_path = Path.join(repo_root(), "README.md")
    readme = File.read!(readme_path)
    assert readme =~ "0.5.0"
    refute readme =~ "~> 0.4.0"

    groups = config[:docs][:groups_for_modules]
    assert is_list(groups) and groups != []

    grouped_modules =
      groups
      |> Enum.flat_map(fn {_group, mods} -> mods end)

    for expected_mod <- [
          ProsemirrorEx.JSON,
          ProsemirrorEx.HTML,
          ProsemirrorEx.Markdown,
          ProsemirrorEx.Tables,
          ProsemirrorEx.Search,
          ProsemirrorEx.Changeset,
          ProsemirrorEx.Migration,
          ProsemirrorEx.Builder,
          ProsemirrorEx.Schema.Tiptap
        ] do
      assert expected_mod in grouped_modules,
             "Expected #{inspect(expected_mod)} to appear in docs()[:groups_for_modules]"
    end
  end
end
