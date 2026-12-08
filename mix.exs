defmodule ProsemirrorEx.MixProject do
  use Mix.Project

  @version "1.0.0"
  @source_url "https://github.com/yammine/prosemirror_ex"

  def project do
    [
      app: :prosemirror_ex,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: description(),
      package: package(),
      source_url: @source_url,
      homepage_url: @source_url,
      docs: docs(),
      dialyzer: dialyzer()
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp description do
    "Pure-Elixir port of ProseMirror (model, transform, tables, search, changeset) " <>
      "with XSS-safe HTML/HEEx, CommonMark + GFM Markdown, race-free AI streaming, " <>
      "full Tiptap schemas, migrations, optional Ecto/Phoenix integrations, and a collaborative editing Authority."
  end

  defp package do
    [
      name: "prosemirror_ex",
      licenses: ["MIT"],
      links: %{
        "GitHub" => @source_url,
        "Docs" => "https://hexdocs.pm/prosemirror_ex",
        "Changelog" => "#{@source_url}/blob/v#{@version}/CHANGELOG.md"
      },
      files: ~w(lib guides assets mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end

  defp docs do
    [
      main: "readme",
      logo: "assets/logo.svg",
      assets: %{"assets" => "assets"},
      canonical: "https://hexdocs.pm/prosemirror_ex",
      nest_modules_by_prefix: [ProsemirrorEx],
      before_closing_body_tag: &mermaid_script/1,
      extras: [
        "README.md",
        {"guides/getting_started.md", title: "Getting Started"},
        {"guides/collaborative_editing.md", title: "Collaborative Editing"},
        {"guides/content_pipelines_and_ai.md", title: "Content Pipelines & AI"},
        {"guides/phoenix_and_ecto.md", title: "Phoenix, Ecto, Tables & Search"},
        {"guides/custom_schemas_and_migrations.md", title: "Custom Schemas & Migrations"},
        {"guides/benchmarks_and_conformance.md", title: "Benchmarks & Conformance"},
        {"guides/upgrading_to_v1.md", title: "Upgrading to v1.0.0"},
        {"CHANGELOG.md", title: "Changelog"}
      ],
      groups_for_extras: [
        Guides: ~r/guides\/.*\.md/
      ],
      source_ref: "v#{@version}",
      source_url: @source_url,
      groups_for_modules: [
        Overview: [
          ProsemirrorEx,
          ProsemirrorEx.JSON
        ],
        "Document Model": [
          ProsemirrorEx.Model,
          ProsemirrorEx.Model.Schema,
          ProsemirrorEx.Model.Node,
          ProsemirrorEx.Model.Fragment,
          ProsemirrorEx.Model.Mark,
          ProsemirrorEx.Model.NodeType,
          ProsemirrorEx.Model.MarkType,
          ProsemirrorEx.Model.ContentMatch,
          ProsemirrorEx.Model.ResolvedPos,
          ProsemirrorEx.Model.Slice,
          ProsemirrorEx.Model.NodeRange,
          ProsemirrorEx.Model.Utf16,
          ProsemirrorEx.Model.RangeError,
          ProsemirrorEx.Model.ReplaceError
        ],
        "Transforms & Diffing": [
          ProsemirrorEx.Transform,
          ProsemirrorEx.Transform.Step,
          ProsemirrorEx.Transform.StepResult,
          ProsemirrorEx.Transform.StepMap,
          ProsemirrorEx.Transform.Mapping,
          ProsemirrorEx.Transform.Mappable,
          ProsemirrorEx.Transform.MapResult,
          ProsemirrorEx.Transform.ReplaceStep,
          ProsemirrorEx.Transform.ReplaceAroundStep,
          ProsemirrorEx.Transform.AddMarkStep,
          ProsemirrorEx.Transform.RemoveMarkStep,
          ProsemirrorEx.Transform.AddNodeMarkStep,
          ProsemirrorEx.Transform.RemoveNodeMarkStep,
          ProsemirrorEx.Transform.AttrStep,
          ProsemirrorEx.Transform.DocAttrStep,
          ProsemirrorEx.Transform.Replace,
          ProsemirrorEx.Transform.Structure,
          ProsemirrorEx.Transform.Mark,
          ProsemirrorEx.Transform.Diff,
          ProsemirrorEx.Transform.TransformError
        ],
        "Schemas, Builder & Testing": [
          ProsemirrorEx.Schema,
          ProsemirrorEx.Schema.Basic,
          ProsemirrorEx.Schema.List,
          ProsemirrorEx.Schema.Tiptap,
          ProsemirrorEx.Schema.OrderedMap,
          ProsemirrorEx.Builder,
          ProsemirrorEx.Testing
        ],
        "Collaborative Editing": [
          ProsemirrorEx.Authority,
          ProsemirrorEx.Authority.Server,
          ProsemirrorEx.Authority.StreamSession,
          ProsemirrorEx.Authority.Broadcaster,
          ProsemirrorEx.Authority.Broadcaster.Process,
          ProsemirrorEx.Authority.Broadcaster.PhoenixPubSub,
          ProsemirrorEx.Authority.Store
        ],
        "Content Pipelines & AI": [
          ProsemirrorEx.HTML,
          ProsemirrorEx.Markdown,
          ProsemirrorEx.Text,
          ProsemirrorEx.Extract,
          ProsemirrorEx.Changeset,
          ProsemirrorEx.Changeset.Change,
          ProsemirrorEx.Changeset.Span,
          ProsemirrorEx.Changeset.StreamCursor,
          ProsemirrorEx.Migration
        ],
        "Tables & Search": [
          ProsemirrorEx.Tables,
          ProsemirrorEx.Tables.TableMap,
          ProsemirrorEx.Tables.TableMap.Rect,
          ProsemirrorEx.Search,
          ProsemirrorEx.Search.Query,
          ProsemirrorEx.Search.Result
        ],
        Integrations: [
          ProsemirrorEx.Ecto,
          ProsemirrorEx.Ecto.Type,
          ProsemirrorEx.Ecto.Validators,
          ProsemirrorEx.Telemetry
        ]
      ]
    ]
  end

  defp mermaid_script(:html) do
    """
    <script defer src="https://cdn.jsdelivr.net/npm/mermaid@11/dist/mermaid.min.js"></script>
    <script>
      window.addEventListener("load", () => {
        if (window.mermaid) {
          mermaid.initialize({ startOnLoad: false, theme: document.body.className.includes("dark") ? "dark" : "default" });
          document.querySelectorAll("pre code.mermaid").forEach((code) => {
            const pre = code.parentElement;
            const div = document.createElement("div");
            div.className = "mermaid";
            div.textContent = code.textContent;
            pre.replaceWith(div);
          });
          mermaid.run();
        }
      });
    </script>
    """
  end

  defp mermaid_script(_), do: ""

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:ecto, "~> 3.11", optional: true},
      {:phoenix_pubsub, "~> 2.1", optional: true},
      {:telemetry, "~> 1.2", optional: true},
      {:stream_data, "~> 1.0", only: [:dev, :test]},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:benchee, "~> 1.3", only: [:dev, :test]}
    ]
  end

  defp dialyzer do
    [
      plt_core_path: "priv/plts",
      plt_local_path: "priv/plts"
    ]
  end
end
