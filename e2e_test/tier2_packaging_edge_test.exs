defmodule ProsemirrorEx.E2E.Tier2PackagingEdgeTest do
  use ExUnit.Case, async: false

  Code.require_file("e2e_helper.exs", __DIR__)

  alias ProsemirrorEx.Authority.Server
  alias ProsemirrorEx.E2EHelper
  alias ProsemirrorEx.Model.{Fragment, Node, Schema, Slice}
  alias ProsemirrorEx.Transform.{Mapping, ReplaceStep, Step, StepMap, Transform}

  @moduletag :e2e
  @moduletag :tier2
  @moduletag :m2

  defp repo_root, do: Path.expand("..", __DIR__)

  defp compile_lib_isolated! do
    extra_pa =
      if Code.ensure_loaded?(Elixir.JSON) do
        []
      else
        ["-pa", Application.app_dir(:jason, "ebin")]
      end

    out_dir =
      Path.join(System.tmp_dir!(), "pm_e2e_isolated_#{System.unique_integer([:positive])}")

    File.mkdir_p!(out_dir)

    lib_files =
      Path.join(repo_root(), "lib/**/*.ex")
      |> Path.wildcard()
      |> Enum.sort()

    {output, status} =
      System.cmd(
        "elixirc",
        ["--warnings-as-errors"] ++ extra_pa ++ ["-o", out_dir | lib_files],
        stderr_to_stdout: true
      )

    {extra_pa, out_dir, output, status}
  end

  test "R1.1: entire lib/ compiles with --warnings-as-errors and runs with zero external deps on Elixir 1.18+" do
    {extra_pa, out_dir, output, status} = compile_lib_isolated!()

    try do
      assert status == 0, "Expected clean elixirc compile without optional deps, got:\n#{output}"
      assert output == "", "Expected zero compiler warnings, got:\n#{output}"

      json_guard =
        if Code.ensure_loaded?(Elixir.JSON) do
          """
          if Code.ensure_loaded?(Jason), do: raise("Jason should not be loaded on Elixir 1.18+")
          unless ProsemirrorEx.JSON.library() == Elixir.JSON, do: raise("Expected stdlib JSON")
          """
        else
          """
          unless ProsemirrorEx.JSON.library() == Jason, do: raise("Expected Jason fallback on Elixir 1.17")
          """
        end

      script = """
      #{json_guard}
      if Code.ensure_loaded?(Phoenix.PubSub), do: raise("Phoenix.PubSub should not be loaded")
      if Code.ensure_loaded?(:telemetry), do: raise(":telemetry should not be loaded")
      if Code.ensure_loaded?(Ecto.Type), do: raise("Ecto.Type should not be loaded")

      schema =
        ProsemirrorEx.Model.Schema.new(%{
          "nodes" => ProsemirrorEx.Schema.Basic.nodes() |> ProsemirrorEx.Schema.List.add_list_nodes("paragraph block*", "block"),
          "marks" => ProsemirrorEx.Schema.Basic.marks()
        })

      doc =
        ProsemirrorEx.Model.Schema.node(schema, "doc", nil, [
          ProsemirrorEx.Model.Schema.node(schema, "paragraph", nil, [
            ProsemirrorEx.Model.Schema.text(schema, "isolated")
          ])
        ])

      {:ok, pid} = ProsemirrorEx.Authority.Server.start_link(schema: schema, doc: doc, max_step_bytes: 1024)
      step = ProsemirrorEx.Transform.ReplaceStep.new(9, 9, ProsemirrorEx.Model.Slice.new(ProsemirrorEx.Model.Fragment.from(ProsemirrorEx.Model.Schema.text(schema, "!")), 0, 0))
      step_json = ProsemirrorEx.Transform.Step.to_json(step)
      ^step_json = ProsemirrorEx.JSON.decode!(ProsemirrorEx.JSON.encode!(step))
      {:ok, 1} = ProsemirrorEx.Authority.Server.receive_steps(pid, "c1", 0, [step_json])
      {doc_json, 1} = ProsemirrorEx.Authority.Server.get_doc(pid)
      ^doc_json = ProsemirrorEx.JSON.decode!(ProsemirrorEx.JSON.encode!(doc_json))
      "null" = ProsemirrorEx.JSON.encode!(ProsemirrorEx.Model.Fragment.empty())
      "null" = ProsemirrorEx.JSON.encode!(ProsemirrorEx.Model.Slice.empty())
      """

      {run_out, run_status} =
        System.cmd("elixir", extra_pa ++ ["-pa", out_dir, "-e", script], stderr_to_stdout: true)

      assert run_status == 0, "Isolated runtime failed:\n#{run_out}"
    after
      File.rm_rf!(out_dir)
    end
  end

  test "R1.1: zero HTML/MD runtime deps and PhoenixPubSub broadcaster fails explicitly when Phoenix.PubSub is absent" do
    deps = Mix.Project.config()[:deps]

    forbidden_runtime_parsers = [
      :floki,
      :earmark,
      :earmark_parser,
      :mdex,
      :cmark,
      :html_entities,
      :meeseeks
    ]

    for dep <- deps do
      name = elem(dep, 0)

      if name in forbidden_runtime_parsers do
        opts = List.last(Tuple.to_list(dep))
        only = if is_list(opts), do: Keyword.get(opts, :only), else: nil

        assert only == :dev or only == :test or (is_list(only) and :prod not in only),
               "Forbidden third-party parser #{inspect(name)} must not be a runtime dependency"
      end
    end

    E2EHelper.require_module!(ProsemirrorEx.Authority.Broadcaster)
    E2EHelper.require_module!(ProsemirrorEx.Authority.Broadcaster.PhoenixPubSub)

    {extra_pa, out_dir, output, status} = compile_lib_isolated!()

    try do
      assert status == 0, "Expected clean elixirc compile, got:\n#{output}"

      script = """
      Process.flag(:trap_exit, true)
      schema = ProsemirrorEx.Schema.Basic.schema()
      doc = ProsemirrorEx.Model.Schema.node(schema, "doc", nil, [
        ProsemirrorEx.Model.Schema.node(schema, "paragraph", nil, [
          ProsemirrorEx.Model.Schema.text(schema, "hello")
        ])
      ])

      broadcaster = {ProsemirrorEx.Authority.Broadcaster.PhoenixPubSub, pubsub: MyApp.PubSub, topic: "doc:1"}

      outcome =
        try do
          case ProsemirrorEx.Authority.Server.start_link(schema: schema, doc: doc, broadcaster: broadcaster) do
            {:ok, pid} ->
              step = ProsemirrorEx.Transform.ReplaceStep.new(6, 6, ProsemirrorEx.Model.Slice.new(ProsemirrorEx.Model.Fragment.from(ProsemirrorEx.Model.Schema.text(schema, "!")), 0, 0))
              res = ProsemirrorEx.Authority.Server.receive_steps(pid, "c1", 0, [ProsemirrorEx.Transform.Step.to_json(step)])
              if Process.alive?(pid), do: GenServer.stop(pid, :normal)
              {:post_start, res}

            {:error, reason} ->
              {:start_error, reason}
          end
        rescue
          e -> {:rescued, e.__struct__, Exception.message(e)}
        end

      case outcome do
        {:start_error, _} -> :ok
        {:rescued, mod, _msg} when mod != UndefinedFunctionError -> :ok
        {:post_start, {:error, _}} -> :ok
        other -> raise("Expected explicit error when Phoenix.PubSub is missing, got: \#{inspect(other)}")
      end
      """

      {run_out, run_status} =
        System.cmd("elixir", extra_pa ++ ["-pa", out_dir, "-e", script], stderr_to_stdout: true)

      assert run_status == 0,
             "Expected explicit PhoenixPubSub error handling without Phoenix.PubSub, got:\n#{run_out}"
    after
      File.rm_rf!(out_dir)
    end
  end

  test "R1.3: Authority, Authority.Server, Transform, and Mapping preserve backwards-compatible edge cases" do
    schema = E2EHelper.basic_schema()

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "edge")])
      ])

    doc_json = Node.to_json(doc)

    server = start_supervised!({Server, schema: schema, doc_json: doc_json, version: 5})
    assert {^doc_json, 5} = Server.get_doc(server)
    assert Server.first_version(server) == 5

    # Invalid subscriber and idempotent double subscribe
    assert {:error, :invalid_subscriber} = Server.subscribe(server, :not_a_pid)
    assert :ok = Server.subscribe(server)
    assert :ok = Server.subscribe(server)

    # Empty step batch succeeds without broadcasting
    assert {:ok, 5} = Server.receive_steps(server, "c1", 5, [])
    refute_receive {:authority_update, _}, 50

    s1 =
      Step.to_json(
        ReplaceStep.new(5, 5, Slice.new(Fragment.from(Schema.text(schema, "!")), 0, 0))
      )

    assert {:ok, 6} = Server.receive_steps(server, "c1", 5, [s1])
    assert_receive {:authority_update, %{version: 6}}, 500
    refute_receive {:authority_update, %{version: 6}}, 50

    # Transform & Mapping preserve chronological order and empty initial invariants
    tr0 = Transform.new(doc)
    assert Transform.steps(tr0) == []
    assert Transform.docs(tr0) == []
    assert Node.eq(Transform.before(tr0), doc)

    tr3 =
      tr0
      |> Transform.insert(5, Schema.text(schema, "1"))
      |> Transform.insert(6, Schema.text(schema, "2"))
      |> Transform.insert(7, Schema.text(schema, "3"))

    assert length(Transform.steps(tr3)) == 3
    assert length(Transform.docs(tr3)) == 3
    assert Node.text_content(List.first(Transform.docs(tr3))) == "edge"
    assert Node.text_content(tr3.doc) == "edge123"

    m0 = Mapping.new()
    assert Mapping.maps(m0) == []

    m3 =
      m0
      |> Mapping.append_map(StepMap.new([1, 0, 1]))
      |> Mapping.append_map(StepMap.new([2, 0, 2]))
      |> Mapping.append_map(StepMap.new([3, 0, 3]))

    assert Enum.map(Mapping.maps(m3), & &1.ranges) == [[1, 0, 1], [2, 0, 2], [3, 0, 3]]
  end

  test "R1.1 / R3.12: examples/collab_demo uses path dep + Authority.Server and examples/schema_demo.exs is valid" do
    collab_mix_path = Path.join(repo_root(), "examples/collab_demo/mix.exs")
    assert File.exists?(collab_mix_path)
    collab_mix = File.read!(collab_mix_path)
    assert collab_mix =~ ~r/\{:prosemirror_ex,\s*path:\s*"\.\.\/\.\."\}/

    doc_server_path = Path.join(repo_root(), "examples/collab_demo/lib/collab_demo/doc_server.ex")
    doc_server_src = File.read!(doc_server_path)
    assert doc_server_src =~ "Authority.Server"
    refute doc_server_src =~ "Authority.new("

    schema_demo_path = Path.join(repo_root(), "examples/schema_demo.exs")
    assert File.exists?(schema_demo_path)
    assert Code.string_to_quoted!(File.read!(schema_demo_path)) != nil
  end

  @tag :m1_fix
  test "R3.1: CI workflow enforces triggers, Elixir >= 1.17 matrix, credo/dialyzer, and deterministic conformance" do
    ci_path = Path.join(repo_root(), ".github/workflows/ci.yml")
    ci = File.read!(ci_path)

    assert ci =~ ~r/on:\s*[\s\S]*push:/
    assert ci =~ ~r/on:\s*[\s\S]*pull_request:/
    assert ci =~ ~r/elixir:\s*"?1\.(1[7-9]|2\d)/
    assert ci =~ "mix credo"
    assert ci =~ "mix dialyzer"

    conformance_dir = Path.join(repo_root(), "test/conformance")
    assert File.dir?(conformance_dir)

    conformance_files = Path.wildcard(Path.join(conformance_dir, "**/*.{js,mjs,cjs,json,exs}"))
    assert conformance_files != []

    for file <- conformance_files do
      assert byte_size(File.read!(file)) > 0
    end
  end

  @tag :m5
  test "R4.7 / R5.8: docs() extras, package() files, and MIX_ENV=dev mix docs build with zero warnings" do
    config = Mix.Project.config()

    extras =
      config[:docs][:extras]
      |> Enum.map(fn
        {path, _opts} when is_binary(path) -> path
        path when is_binary(path) -> path
      end)

    for extra <- extras do
      assert File.exists?(Path.join(repo_root(), extra)),
             "Expected docs()[:extras] entry #{inspect(extra)} to exist on disk"
    end

    pkg_files = config[:package][:files]
    assert "CHANGELOG.md" in pkg_files
    assert "guides" in pkg_files

    for entry <- pkg_files do
      assert File.exists?(Path.join(repo_root(), entry)),
             "Expected package()[:files] entry #{inspect(entry)} to exist on disk"
    end

    tmp_doc_dir =
      Path.join(
        System.tmp_dir!(),
        "pm_e2e_docs_#{System.unique_integer([:positive])}"
      )

    try do
      {output, status} =
        System.cmd("mix", ["docs", "--output", tmp_doc_dir],
          cd: repo_root(),
          env: [{"MIX_ENV", "dev"}],
          stderr_to_stdout: true
        )

      assert status == 0, "Expected MIX_ENV=dev mix docs to succeed, got:\n#{output}"
      refute output =~ ~r/\bwarning:/i, "Unexpected warnings in mix docs output:\n#{output}"
      assert File.exists?(Path.join(tmp_doc_dir, "index.html"))
    after
      File.rm_rf!(tmp_doc_dir)
    end
  end

  @tag :m5
  test "R5.7 / R5.8: CHANGELOG.md, README.md, bench/ AST, optional :ecto, and linear scaling smoke check" do
    changelog = File.read!(Path.join(repo_root(), "CHANGELOG.md"))
    assert changelog =~ "0.5.0"
    assert changelog =~ "0.4.0"

    readme = File.read!(Path.join(repo_root(), "README.md"))

    for keyword <- [
          "HTML",
          "Markdown",
          "Ecto",
          "Tables",
          "Search",
          "Changeset",
          "Migration",
          "Authority"
        ] do
      assert readme =~ keyword, "Expected README.md to document #{keyword}"
    end

    deps_by_name =
      Mix.Project.config()[:deps]
      |> Map.new(fn dep ->
        opts =
          case Tuple.to_list(dep) do
            [_, _, o] when is_list(o) -> o
            [_, o] when is_list(o) -> o
            _ -> []
          end

        {elem(dep, 0), opts}
      end)

    assert Map.has_key?(deps_by_name, :ecto)
    assert Keyword.get(deps_by_name[:ecto], :optional, false) == true

    bench_files = Path.wildcard(Path.join(repo_root(), "bench/**/*.exs"))
    assert bench_files != []

    for bench_file <- bench_files do
      src = File.read!(bench_file)
      assert Code.string_to_quoted!(src) != nil
      assert src =~ "Benchee"
    end

    # Bounded linear scaling smoke check on 2,000 sequential Transform/Mapping appends
    schema = E2EHelper.basic_schema()

    doc =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "s")])
      ])

    {elapsed_us, tr} =
      :timer.tc(fn ->
        Enum.reduce(1..2_000, Transform.new(doc), fn idx, acc ->
          Transform.insert(acc, idx + 1, Schema.text(schema, "x"))
        end)
      end)

    assert length(Transform.steps(tr)) == 2_000
    assert length(Mapping.maps(tr.mapping)) == 2_000
    assert elapsed_us < 5_000_000
  end
end
