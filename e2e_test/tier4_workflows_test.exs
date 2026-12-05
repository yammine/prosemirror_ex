defmodule ProsemirrorEx.E2E.Tier4WorkflowsTest do
  use ExUnit.Case, async: false

  Code.require_file("e2e_helper.exs", __DIR__)

  alias ProsemirrorEx.{Authority, E2EHelper}
  alias ProsemirrorEx.Authority.Server
  alias ProsemirrorEx.Model.{Fragment, Node, Schema, Slice, Utf16}
  alias ProsemirrorEx.Schema.Basic
  alias ProsemirrorEx.Schema.List, as: SchemaList
  alias ProsemirrorEx.Transform.{Mapping, ReplaceStep, Step, Transform}

  @moduletag :e2e
  @moduletag :tier4

  @ordered_map ProsemirrorEx.Schema.OrderedMap
  @tiptap ProsemirrorEx.Schema.Tiptap
  @builder ProsemirrorEx.Builder
  @testing ProsemirrorEx.Testing
  @text_mod ProsemirrorEx.Text
  @extract_mod ProsemirrorEx.Extract
  @html_mod ProsemirrorEx.HTML
  @markdown_mod ProsemirrorEx.Markdown
  @tables_mod ProsemirrorEx.Tables
  @table_map_mod ProsemirrorEx.Tables.TableMap
  @search_mod ProsemirrorEx.Search
  @changeset_mod ProsemirrorEx.Changeset
  @migration_mod ProsemirrorEx.Migration
  @broadcaster_mod ProsemirrorEx.Authority.Broadcaster
  @store_mod ProsemirrorEx.Authority.Store
  @ecto_type_mod ProsemirrorEx.Ecto.Type
  @ecto_validators_mod ProsemirrorEx.Ecto.Validators

  # ── Dynamic Zero-Warning Dispatch Helpers ───────────────────────────

  defp call_first!(mod, candidates) do
    E2EHelper.require_module!(mod)

    case Enum.find(candidates, fn {fun, args} ->
           function_exported?(mod, fun, length(args))
         end) do
      {fun, args} ->
        apply(mod, fun, args)

      nil ->
        tried =
          Enum.map_join(candidates, ", ", fn {fun, args} -> "#{fun}/#{length(args)}" end)

        flunk("Expected #{inspect(mod)} to export one of: #{tried}")
    end
  end

  defp unwrap_doc!({:ok, %Node{} = doc}), do: doc
  defp unwrap_doc!(%Node{} = doc), do: doc

  defp unwrap_doc!(other),
    do: flunk("Expected %Node{} or {:ok, %Node{}}, got: #{inspect(other)}")

  defp unwrap_binary!({:safe, io}), do: IO.iodata_to_binary(io)
  defp unwrap_binary!({:ok, io}), do: IO.iodata_to_binary(io)
  defp unwrap_binary!(io) when is_binary(io) or is_list(io), do: IO.iodata_to_binary(io)

  defp normalize_tr!({:ok, %Transform{} = tr}), do: tr
  defp normalize_tr!(%Transform{} = tr), do: tr
  defp normalize_tr!(other), do: flunk("Expected Transform result, got: #{inspect(other)}")

  defp get_field(entry, keys) when is_map(entry) do
    Enum.find_value(keys, fn k ->
      case Map.fetch(entry, k) do
        {:ok, v} -> v
        :error -> nil
      end
    end)
  end

  defp find_type_name!(type_map, candidates) do
    Enum.find(candidates, &Map.has_key?(type_map, &1)) ||
      flunk(
        "Expected schema types #{inspect(Map.keys(type_map))} to include one of #{inspect(candidates)}"
      )
  end

  defp find_text_pos!(doc, target) do
    found =
      Node.nodes_between(doc, 0, doc.content.size, fn node, pos, _parent, _idx ->
        if is_binary(node.text) and String.contains?(node.text, target) do
          {offset, _len} = :binary.match(node.text, target)
          utf16_offset = Utf16.byte_offset_to_utf16(node.text, offset)
          throw({:found, pos + utf16_offset})
        end

        true
      end)

    flunk("Could not find text #{inspect(target)} in doc: #{inspect(found)}")
  catch
    {:found, pos} -> pos
  end

  defp wait_until(fun, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    if fun.() do
      true
    else
      if System.monotonic_time(:millisecond) < deadline do
        Process.sleep(10)
        do_wait_until(fun, deadline)
      else
        false
      end
    end
  end

  # ── Authority Helpers (Broadcaster, Store, Server.transform) ──────────

  defp compile_test_broadcaster! do
    broadcaster_mod = E2EHelper.require_module!(@broadcaster_mod)
    callbacks = broadcaster_mod.behaviour_info(:callbacks)
    uniq = System.unique_integer([:positive])
    mod = Module.concat([ProsemirrorEx.E2E, "Tier4Broadcaster#{uniq}"])

    init_clause =
      if {:init, 1} in callbacks, do: "def init(opts), do: {:ok, opts}\n", else: ""

    broadcast_clause =
      cond do
        {:broadcast, 2} in callbacks ->
          """
          def broadcast(opts, payload) do
            target = Keyword.fetch!(opts, :target)
            send(target, {:broadcaster_event, opts, payload})
            :ok
          end
          """

        {:broadcast, 3} in callbacks ->
          """
          def broadcast(opts, _topic, payload) do
            target = Keyword.fetch!(opts, :target)
            send(target, {:broadcaster_event, opts, payload})
            :ok
          end
          """

        true ->
          flunk("Unexpected Broadcaster callbacks: #{inspect(callbacks)}")
      end

    Code.compile_string("""
    defmodule #{inspect(mod)} do
      @behaviour #{inspect(broadcaster_mod)}
      #{init_clause}
      #{broadcast_clause}
    end
    """)

    mod
  end

  defp compile_test_store!(agent_pid) do
    store_mod = E2EHelper.require_module!(@store_mod)
    callbacks = store_mod.behaviour_info(:callbacks)
    assert callbacks != []

    callbacks =
      if {:append_steps, 5} in callbacks do
        List.delete(callbacks, {:append_steps, 4})
      else
        callbacks
      end

    uniq = System.unique_integer([:positive])
    mod = Module.concat([ProsemirrorEx.E2E, "Tier4Store#{uniq}"])

    clauses =
      Enum.map_join(callbacks, "\n", fn
        {:init, 1} ->
          "def init(opts), do: {:ok, opts}"

        {:load, 1} ->
          """
          def load(opts) do
            agent = Keyword.fetch!(opts, :agent)
            Agent.get(agent, fn state ->
              case state do
                nil -> {:ok, nil}
                saved -> {:ok, saved}
              end
            end)
          end
          """

        {:load, 2} ->
          """
          def load(_doc_id, opts) do
            agent = Keyword.fetch!(opts, :agent)
            Agent.get(agent, fn state ->
              case state do
                nil -> {:ok, nil}
                saved -> {:ok, saved}
              end
            end)
          end
          """

        {:save_snapshot, 2} ->
          """
          def save_snapshot(opts, snapshot) do
            agent = Keyword.fetch!(opts, :agent)
            Agent.update(agent, fn _ -> snapshot end)
            :ok
          end
          """

        {:save_snapshot, 3} ->
          """
          def save_snapshot(opts, version, doc_json) do
            agent = Keyword.fetch!(opts, :agent)
            Agent.update(agent, fn prev ->
              Map.merge(prev || %{}, %{version: version, doc_json: doc_json})
            end)
            :ok
          end
          """

        {:append_steps, 3} ->
          """
          def append_steps(opts, steps_json, client_ids) do
            agent = Keyword.fetch!(opts, :agent)
            Agent.update(agent, fn prev ->
              prev = prev || %{steps: [], step_client_ids: [], version: 0}
              %{prev |
                steps: (prev[:steps] || []) ++ steps_json,
                step_client_ids: (prev[:step_client_ids] || []) ++ client_ids,
                version: (prev[:version] || 0) + length(steps_json)
              }
            end)
            :ok
          end
          """

        {:append_steps, 4} ->
          """
          def append_steps(opts, new_version, steps_json, client_ids) do
            agent = Keyword.fetch!(opts, :agent)
            Agent.update(agent, fn prev ->
              prev = prev || %{steps: [], step_client_ids: [], version: 0}
              %{prev |
                version: new_version,
                steps: (prev[:steps] || []) ++ steps_json,
                step_client_ids: (prev[:step_client_ids] || []) ++ client_ids
              }
            end)
            :ok
          end
          """

        {:append_steps, 5} ->
          """
          def append_steps(opts, new_version, steps_json, client_ids, doc_json) do
            agent = Keyword.fetch!(opts, :agent)
            Agent.update(agent, fn prev ->
              prev = prev || %{steps: [], step_client_ids: [], version: 0, doc_json: nil}
              Map.merge(prev, %{
                version: new_version,
                doc_json: doc_json,
                steps: (prev[:steps] || []) ++ steps_json,
                step_client_ids: (prev[:step_client_ids] || []) ++ client_ids
              })
            end)
            :ok
          end
          """

        {:save, 2} ->
          """
          def save(opts, state) do
            agent = Keyword.fetch!(opts, :agent)
            Agent.update(agent, fn _ -> state end)
            :ok
          end
          """

        {:persist, 2} ->
          """
          def persist(opts, state) do
            agent = Keyword.fetch!(opts, :agent)
            Agent.update(agent, fn _ -> state end)
            :ok
          end
          """

        other ->
          flunk("Unsupported Authority.Store callback #{inspect(other)}")
      end)

    Code.compile_string("""
    defmodule #{inspect(mod)} do
      @behaviour #{inspect(store_mod)}
      #{clauses}
    end
    """)

    {mod, [agent: agent_pid]}
  end

  defp server_transform!(server, client_id, fun) do
    cond do
      function_exported?(Server, :transform, 3) ->
        apply(Server, :transform, [server, client_id, fun])

      function_exported?(Server, :transform, 4) ->
        apply(Server, :transform, [server, client_id, fun, []])

      true ->
        flunk("Expected #{inspect(Server)}.transform/3 or /4 to be exported")
    end
  end

  # ── Schemas & DSL Helpers ────────────────────────────────────────────

  defp om_from!(entries), do: call_first!(@ordered_map, [{:from, [entries]}, {:new, [entries]}])

  defp om_to_list!(om) do
    E2EHelper.require_module!(@ordered_map)

    if function_exported?(@ordered_map, :to_list, 1),
      do: apply(@ordered_map, :to_list, [om]),
      else: Enum.to_list(om)
  end

  defp om_add_after!(om, target, key, val) do
    call_first!(@ordered_map, [
      {:add_after, [om, target, key, val]},
      {:add_after, [om, target, [{key, val}]]},
      {:add_after, [om, target, {key, val}]},
      {:add_after, [om, target, %{key => val}]}
    ])
  end

  defp tiptap_nodes! do
    call_first!(@tiptap, [{:nodes, []}, {:nodes, [[]]}, {:nodes, [%{}]}])
  end

  defp tiptap_marks! do
    call_first!(@tiptap, [{:marks, []}, {:marks, [[]]}, {:marks, [%{}]}])
  end

  defp b_node!(schema, type_name, attrs, children) do
    E2EHelper.require_module!(@builder)

    cond do
      function_exported?(@builder, :node, 4) ->
        apply(@builder, :node, [schema, type_name, attrs, children])

      attrs in [nil, %{}] and function_exported?(@builder, :node, 3) ->
        apply(@builder, :node, [schema, type_name, children])

      function_exported?(@builder, :for_schema, 1) ->
        dsl = apply(@builder, :for_schema, [schema])
        invoke_dsl_node!(dsl, type_name, attrs, children)

      function_exported?(@builder, :builders, 1) ->
        dsl = apply(@builder, :builders, [schema])
        invoke_dsl_node!(dsl, type_name, attrs, children)

      true ->
        flunk(
          "Expected #{inspect(@builder)} to export node/4, node/3, for_schema/1, or builders/1"
        )
    end
  end

  defp b_leaf!(schema, type_name, attrs) do
    E2EHelper.require_module!(@builder)

    cond do
      function_exported?(@builder, :leaf, 3) ->
        apply(@builder, :leaf, [schema, type_name, attrs])

      attrs in [nil, %{}] and function_exported?(@builder, :leaf, 2) ->
        apply(@builder, :leaf, [schema, type_name])

      function_exported?(@builder, :node, 4) ->
        apply(@builder, :node, [schema, type_name, attrs, []])

      function_exported?(@builder, :for_schema, 1) ->
        dsl = apply(@builder, :for_schema, [schema])
        fun = Map.get(dsl, type_name) || Map.get(dsl, String.to_atom(type_name))
        if is_function(fun, 1), do: fun.(attrs || %{}), else: fun.()

      function_exported?(@builder, :builders, 1) ->
        dsl = apply(@builder, :builders, [schema])
        fun = Map.get(dsl, type_name) || Map.get(dsl, String.to_atom(type_name))
        if is_function(fun, 1), do: fun.(attrs || %{}), else: fun.()

      true ->
        flunk("Expected #{inspect(@builder)} to export leaf/3, node/4, or for_schema/1")
    end
  end

  defp b_mark!(schema, mark_name, attrs, children) do
    E2EHelper.require_module!(@builder)

    cond do
      function_exported?(@builder, :mark, 4) ->
        apply(@builder, :mark, [schema, mark_name, attrs, children])

      attrs in [nil, %{}] and function_exported?(@builder, :mark, 3) ->
        apply(@builder, :mark, [schema, mark_name, children])

      function_exported?(@builder, :for_schema, 1) ->
        dsl = apply(@builder, :for_schema, [schema])
        invoke_dsl_mark!(dsl, mark_name, attrs, children)

      function_exported?(@builder, :builders, 1) ->
        dsl = apply(@builder, :builders, [schema])
        invoke_dsl_mark!(dsl, mark_name, attrs, children)

      true ->
        flunk(
          "Expected #{inspect(@builder)} to export mark/4, mark/3, for_schema/1, or builders/1"
        )
    end
  end

  defp invoke_dsl_node!(dsl, name, attrs, children) when is_map(dsl) do
    fun = Map.get(dsl, name) || Map.get(dsl, String.to_atom(name))
    unless is_function(fun), do: flunk("Missing builder function for node #{inspect(name)}")

    cond do
      is_function(fun, 2) -> fun.(attrs || %{}, children)
      is_function(fun, 1) and attrs in [nil, %{}] -> fun.(children)
      true -> flunk("Unexpected arity for node builder #{inspect(name)}")
    end
  end

  defp invoke_dsl_mark!(dsl, name, attrs, children) when is_map(dsl) do
    fun = Map.get(dsl, name) || Map.get(dsl, String.to_atom(name))
    unless is_function(fun), do: flunk("Missing builder function for mark #{inspect(name)}")

    cond do
      is_function(fun, 2) -> fun.(attrs || %{}, children)
      is_function(fun, 1) and attrs in [nil, %{}] -> fun.(children)
      true -> flunk("Unexpected arity for mark builder #{inspect(name)}")
    end
  end

  defp t_node!(built), do: E2EHelper.call_or_fail!(@testing, :node, [built])
  defp t_tag!(built, name), do: E2EHelper.call_or_fail!(@testing, :tag, [built, name])
  defp t_eq!(a, b), do: E2EHelper.call_or_fail!(@testing, :eq, [a, b])

  # ── Content Pipelines (Text, Extract, HTML, Markdown) ────────────────

  defp text_plain!(doc) do
    call_first!(@text_mod, [
      {:to_text, [doc]},
      {:plain_text, [doc]},
      {:text, [doc]},
      {:extract, [doc]}
    ])
  end

  defp text_word_count!(doc) do
    E2EHelper.require_module!(@text_mod)

    cond do
      function_exported?(@text_mod, :word_count, 1) ->
        apply(@text_mod, :word_count, [doc])

      function_exported?(@text_mod, :count_words, 1) ->
        apply(@text_mod, :count_words, [doc])

      function_exported?(@text_mod, :stats, 1) ->
        apply(@text_mod, :stats, [doc]) |> get_field([:words, :word_count, "words", "word_count"])

      true ->
        flunk("Expected #{inspect(@text_mod)} word_count/1, count_words/1, or stats/1")
    end
  end

  defp extract_toc!(doc), do: call_first!(@extract_mod, [{:toc, [doc]}, {:headings, [doc]}])
  defp extract_links!(doc), do: E2EHelper.call_or_fail!(@extract_mod, :links, [doc])
  defp extract_mentions!(doc), do: E2EHelper.call_or_fail!(@extract_mod, :mentions, [doc])

  defp html_to_html!(doc), do: call_first!(@html_mod, [{:to_html, [doc]}]) |> unwrap_binary!()

  defp html_to_heex!(doc),
    do: call_first!(@html_mod, [{:to_heex, [doc]}, {:to_heex, [doc, []]}]) |> unwrap_binary!()

  defp html_parse!(schema, html),
    do:
      call_first!(@html_mod, [{:parse, [schema, html]}, {:parse, [html, schema]}])
      |> unwrap_doc!()

  defp md_parse!(schema, md),
    do:
      call_first!(@markdown_mod, [{:parse, [schema, md]}, {:parse, [md, schema]}])
      |> unwrap_doc!()

  defp md_serialize!(doc, schema),
    do:
      call_first!(@markdown_mod, [{:serialize, [doc]}, {:serialize, [doc, schema]}])
      |> unwrap_binary!()

  # ── Changeset, Diff, StreamCursor, Migration ─────────────────────────

  defp call_transform_diff!(doc_a, doc_b) do
    res =
      cond do
        Code.ensure_loaded?(ProsemirrorEx.Transform) and
            function_exported?(ProsemirrorEx.Transform, :diff, 2) ->
          apply(ProsemirrorEx.Transform, :diff, [doc_a, doc_b])

        function_exported?(Transform, :diff, 2) ->
          apply(Transform, :diff, [doc_a, doc_b])

        true ->
          flunk("Expected Transform.diff/2 to be exported")
      end

    normalize_tr!(res)
  end

  defp create_changeset!(doc) do
    call_first!(@changeset_mod, [{:create, [doc]}, {:create, [doc, nil]}, {:new, [doc]}])
  end

  defp add_changeset_steps!(cs, %Transform{} = tr, data) do
    maps = Mapping.maps(tr.mapping)
    step_data = Elixir.List.duplicate(data, length(maps))

    call_first!(@changeset_mod, [
      {:add_steps, [cs, tr.doc, maps, step_data]},
      {:add_steps, [cs, tr, data]}
    ])
  end

  defp simplify_changeset!(cs) do
    call_first!(@changeset_mod, [
      {:simplify_changes, [cs.changes, cs.doc]},
      {:simplify_changes, [cs]},
      {:simplify, [cs]}
    ])
  end

  defp stream_cursor_mod! do
    candidates = [
      ProsemirrorEx.Changeset.StreamCursor,
      ProsemirrorEx.Transform.StreamCursor,
      ProsemirrorEx.StreamCursor,
      ProsemirrorEx.Changeset.AICursor
    ]

    Enum.find(candidates, &Code.ensure_loaded?/1) ||
      flunk("Expected streaming AI cursor module (#{inspect(candidates)}) to be loaded")
  end

  defp cursor_new!(doc, pos),
    do: call_first!(stream_cursor_mod!(), [{:new, [doc, pos]}, {:create, [doc, pos]}])

  defp cursor_insert!(cursor, doc, chunk) do
    call_first!(stream_cursor_mod!(), [
      {:insert, [cursor, doc, chunk]},
      {:push, [cursor, doc, chunk]},
      {:append, [cursor, doc, chunk]},
      {:insert_chunk, [cursor, doc, chunk]}
    ])
  end

  defp cursor_map!(cursor, mapping),
    do: E2EHelper.call_or_fail!(stream_cursor_mod!(), :map, [cursor, mapping])

  defp run_migration!(json, upcasters, schema) do
    call_first!(@migration_mod, [
      {:migrate, [json, upcasters, schema]},
      {:upcast, [json, upcasters, schema]},
      {:run, [json, upcasters, schema]}
    ])
  end

  defp transform_nodes(map, fun) when is_map(map) do
    updated = fun.(map)

    case Map.get(updated, "content") do
      list when is_list(list) ->
        Map.put(updated, "content", Enum.map(list, &transform_nodes(&1, fun)))

      _ ->
        updated
    end
  end

  defp transform_marks(map, fun) when is_map(map) do
    updated =
      case Map.get(map, "marks") do
        marks when is_list(marks) -> Map.put(map, "marks", Enum.map(marks, fun))
        _ -> map
      end

    case Map.get(updated, "content") do
      list when is_list(list) ->
        Map.put(updated, "content", Enum.map(list, &transform_marks(&1, fun)))

      _ ->
        updated
    end
  end

  # ── Tables, Lists, Search, Ecto ──────────────────────────────────────

  defp table_list_schema do
    E2EHelper.require_module!(@tables_mod)
    opts = %{table_group: "block", cell_content: "block+"}
    raw_nodes = call_first!(@tables_mod, [{:table_nodes, [opts]}, {:table_nodes, []}])
    table_entries = if is_list(raw_nodes), do: raw_nodes, else: Map.to_list(raw_nodes)

    nodes =
      Basic.nodes()
      |> SchemaList.add_list_nodes("paragraph block*", "block")
      |> Kernel.++(table_entries)

    Schema.new(%{"nodes" => nodes, "marks" => Basic.marks()})
  end

  defp get_table_map!(table_node),
    do: call_first!(@table_map_mod, [{:get, [table_node]}, {:compute, [table_node]}])

  defp call_fix_tables!(doc) do
    E2EHelper.require_module!(@tables_mod)

    cond do
      function_exported?(@tables_mod, :fix_tables, 1) ->
        case apply(@tables_mod, :fix_tables, [doc]) do
          %Transform{} = tr -> tr.doc
          {:ok, %Transform{} = tr} -> tr.doc
          %Node{} = fixed_doc -> fixed_doc
          {:ok, %Node{} = fixed_doc} -> fixed_doc
          nil -> doc
        end

      function_exported?(@tables_mod, :fix_tables, 2) ->
        case apply(@tables_mod, :fix_tables, [Transform.new(doc), doc]) do
          %Transform{} = tr -> tr.doc
          {:ok, %Transform{} = tr} -> tr.doc
          nil -> doc
        end

      true ->
        flunk("Expected #{inspect(@tables_mod)}.fix_tables/1-2 to be exported")
    end
  end

  defp call_split_list_item!(%Transform{} = tr, pos, item_type) do
    E2EHelper.require_module!(SchemaList)

    call_first!(SchemaList, [
      {:split_list_item, [tr, pos, item_type]},
      {:split_list_item, [tr, pos, item_type, nil]}
    ])
    |> normalize_tr!()
  end

  defp call_sink_list_item!(%Transform{} = tr, pos, item_type) do
    E2EHelper.call_or_fail!(SchemaList, :sink_list_item, [tr, pos, item_type])
    |> normalize_tr!()
  end

  defp run_search!(doc, query, opts),
    do: call_first!(@search_mod, [{:find, [doc, query, opts]}, {:search, [doc, query, opts]}])

  defp run_replace_all!(tr, query, replacement, opts),
    do:
      call_first!(@search_mod, [{:replace_all, [tr, query, replacement, opts]}])
      |> normalize_tr!()

  defp compile_ecto_schema_module!(schema) do
    E2EHelper.require_module!(Ecto.Schema)
    E2EHelper.require_module!(Ecto.Changeset)
    E2EHelper.require_module!(@ecto_type_mod)
    E2EHelper.require_module!(@ecto_validators_mod)

    uniq = System.unique_integer([:positive])
    mod_name = "ProsemirrorEx.E2E.Tier4EctoDoc#{uniq}"
    pt_key = {__MODULE__, :schema, uniq}
    :persistent_term.put(pt_key, schema)

    try do
      code = """
      defmodule #{mod_name} do
        use Ecto.Schema

        @pm_schema :persistent_term.get(#{inspect(pt_key)})

        embedded_schema do
          field :content, ProsemirrorEx.Ecto.Type, pm_schema: @pm_schema
        end
      end
      """

      [{compiled_mod, _}] = Code.compile_string(code)
      compiled_mod
    after
      :persistent_term.erase(pt_key)
    end
  end

  defp ecto_init(schema) do
    E2EHelper.require_module!(Ecto.Type)
    mod = E2EHelper.require_module!(@ecto_type_mod)
    if function_exported?(mod, :init, 1), do: apply(mod, :init, [[schema: schema]]), else: schema
  end

  defp ecto_cast(value, params),
    do:
      call_first!(E2EHelper.require_module!(@ecto_type_mod), [
        {:cast, [value, params]},
        {:cast, [value]}
      ])

  defp ecto_dump(value, params),
    do:
      call_first!(E2EHelper.require_module!(@ecto_type_mod), [
        {:dump, [value, nil, params]},
        {:dump, [value, params]}
      ])

  defp ecto_load(value, params),
    do:
      call_first!(E2EHelper.require_module!(@ecto_type_mod), [
        {:load, [value, nil, params]},
        {:load, [value, params]}
      ])

  defp apply_doc_validator(changeset, field, schema) do
    mod = E2EHelper.require_module!(@ecto_validators_mod)

    call_first!(mod, [
      {:validate_document, [changeset, field, [schema: schema]]},
      {:validate_document, [changeset, field]},
      {:validate_prosemirror, [changeset, field, [schema: schema]]},
      {:validate_prosemirror, [changeset, field]},
      {:validate_schema, [changeset, field, schema]}
    ])
  end

  defp mention_rich_schema do
    mention_spec = %{
      "inline" => true,
      "group" => "inline",
      "atom" => true,
      "attrs" => %{
        "id" => %{"default" => "", "validate" => "string"},
        "label" => %{"default" => "", "validate" => "string"}
      },
      "leafText" => fn node -> node.attrs["label"] end,
      "toDOM" => fn node ->
        {"span", %{"class" => "mention", "data-mention-id" => node.attrs["id"]},
         [node.attrs["label"]]}
      end
    }

    nodes =
      Basic.nodes()
      |> SchemaList.add_list_nodes("paragraph block*", "block")
      |> om_from!()
      |> om_add_after!("hard_break", "mention", mention_spec)
      |> om_to_list!()

    Schema.new(%{"nodes" => nodes, "marks" => Basic.marks()})
  end

  # ── Tier 4 Real-World Workflows (6 end-to-end scenarios) ─────────────

  @tag :m1_fix
  @tag :m2
  @tag :m5
  test "Workflow 1: Multi-client collaborative editing roundtrip with catch-up, rebase, idempotency & JSON wire sync" do
    schema = E2EHelper.list_schema()
    broadcaster = compile_test_broadcaster!()

    doc0 =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Collab")]),
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Hello world")])
      ])

    # Optional telemetry verification when :telemetry is loaded
    telemetry_loaded? = Code.ensure_loaded?(:telemetry)
    handler_id = "e2e-wf1-telemetry-#{System.unique_integer([:positive])}"

    if telemetry_loaded? do
      parent = self()

      events = [
        [:prosemirror_ex, :authority_server, :receive_steps, :stop],
        [:prosemirror_ex, :authority_server, :receive_steps],
        [:prosemirror_ex, :authority, :receive_steps]
      ]

      on_exit(fn -> apply(:telemetry, :detach, [handler_id]) end)

      :ok =
        apply(:telemetry, :attach_many, [
          handler_id,
          events,
          fn ev, meas, meta, pid -> send(pid, {:wf1_tele, ev, meas, meta}) end,
          parent
        ])
    end

    server =
      start_supervised!(
        {Server,
         schema: schema,
         doc: doc0,
         catch_up_on_mismatch: true,
         broadcaster: {broadcaster, target: self()}}
      )

    # Client A appends " 👋" at end of paragraph (<0><h1>Collab</h1><8><p><9>Hello world</20></p><21>)
    step_a = ReplaceStep.new(20, 20, Slice.new(Fragment.from(Schema.text(schema, " 👋")), 0, 0))
    step_a_wire = step_a |> JSON.encode!() |> JSON.decode!()

    assert {:ok, 1} =
             E2EHelper.call_or_fail!(Server, :receive_steps, [
               server,
               "client_a",
               0,
               [step_a_wire],
               [idempotency_key: "wf1-a-1"]
             ])

    assert_receive {:broadcaster_event, _,
                    %{version: 1, steps: [^step_a_wire], client_ids: ["client_a"]}},
                   500

    doc_a_local = Step.apply(step_a, doc0).doc

    # Client B (stale at version 0) inserts "Urgent: " at start of paragraph (pos 9)
    step_b =
      ReplaceStep.new(9, 9, Slice.new(Fragment.from(Schema.text(schema, "Urgent: ")), 0, 0))

    step_b_wire = step_b |> JSON.encode!() |> JSON.decode!()

    assert {:error,
            {:version_mismatch, %{version: 1, steps: [^step_a_wire], client_ids: ["client_a"]}}} =
             E2EHelper.call_or_fail!(Server, :receive_steps, [
               server,
               "client_b",
               0,
               [step_b_wire],
               [idempotency_key: "wf1-b-1"]
             ])

    # Client B applies missed steps to local Authority shadow and rebases step_b
    auth_b = Authority.new(schema, doc0)
    {:ok, missed_a} = E2EHelper.call_or_fail!(Step, :decode, [schema, step_a_wire])
    {:ok, auth_b} = Authority.receive_steps(auth_b, "client_a", 0, [missed_a])

    rebased_b_steps =
      case E2EHelper.call_or_fail!(Authority, :rebase_steps, [auth_b, 0, [step_b]]) do
        {:ok, steps} -> steps
        {:ok, steps, %Mapping{}} -> steps
      end

    rebased_b_wire = Enum.map(rebased_b_steps, &(&1 |> JSON.encode!() |> JSON.decode!()))

    assert {:ok, 2} =
             E2EHelper.call_or_fail!(Server, :receive_steps, [
               server,
               "client_b",
               1,
               rebased_b_wire,
               [idempotency_key: "wf1-b-2"]
             ])

    assert_receive {:broadcaster_event, _,
                    %{version: 2, steps: ^rebased_b_wire, client_ids: ["client_b"]}},
                   500

    # Client B network retry with identical idempotency_key returns {:ok, 2} with zero duplicate broadcast
    assert {:ok, 2} =
             E2EHelper.call_or_fail!(Server, :receive_steps, [
               server,
               "client_b",
               1,
               rebased_b_wire,
               [idempotency_key: "wf1-b-2"]
             ])

    refute_receive {:broadcaster_event, _, _}, 50

    # Client A catches up from version 1
    {:ok, missed_for_a_json, ["client_b"]} = Server.steps_since(server, 1)

    doc_a_converged =
      Enum.reduce(missed_for_a_json, doc_a_local, fn s_json, cur ->
        {:ok, s} = E2EHelper.call_or_fail!(Step, :decode, [schema, s_json])
        Step.apply(s, cur).doc
      end)

    # Client C joins via Server.get_doc/1 and validates over safe decode/validate APIs
    {srv_doc_json, 2} = Server.get_doc(server)
    assert {:ok, %Node{} = doc_c} = E2EHelper.call_or_fail!(Node, :decode, [schema, srv_doc_json])
    validate_res = E2EHelper.call_or_fail!(Node, :validate, [doc_c])
    assert validate_res == :ok or match?({:ok, %Node{}}, validate_res)

    E2EHelper.assert_valid_doc!(doc_a_converged)
    E2EHelper.assert_valid_doc!(doc_c)
    assert Node.eq(doc_a_converged, doc_c)
    assert JSON.encode!(Node.to_json(doc_a_converged)) == JSON.encode!(srv_doc_json)
    assert Node.text_content(doc_c) == "CollabUrgent: Hello world 👋"
  end

  @tag :m3
  @tag :m4
  test "Workflow 2: LLM rewrite diff -> Changeset track changes -> AI streaming cursor -> Extract & export" do
    schema = mention_rich_schema()

    doc_orig =
      b_node!(schema, "doc", nil, [
        b_node!(schema, "heading", %{"level" => 1}, ["Project Plan"]),
        b_node!(schema, "paragraph", nil, [
          "Draft for ",
          b_leaf!(schema, "mention", %{"id" => "u1", "label" => "@alice"}),
          " at ",
          b_mark!(schema, "link", %{"href" => "https://elixir-lang.org", "title" => "Elixir"}, [
            "docs"
          ]),
          "."
        ])
      ])
      |> t_node!()

    E2EHelper.assert_valid_doc!(doc_orig)

    # LLM rewrites paragraph & promotes heading clarity
    built_llm =
      b_node!(schema, "doc", nil, [
        b_node!(schema, "heading", %{"level" => 1}, ["Project Plan v2"]),
        b_node!(schema, "paragraph", nil, [
          "Final spec for ",
          b_leaf!(schema, "mention", %{"id" => "u1", "label" => "@alice"}),
          " at ",
          b_mark!(schema, "link", %{"href" => "https://elixir-lang.org", "title" => "Elixir"}, [
            "docs"
          ]),
          " — status: <a>."
        ])
      ])

    doc_llm = t_node!(built_llm)

    diff_tr = call_transform_diff!(doc_orig, doc_llm)
    E2EHelper.assert_valid_doc!(diff_tr.doc)
    assert Node.eq(diff_tr.doc, doc_llm)

    cs =
      create_changeset!(doc_orig)
      |> add_changeset_steps!(diff_tr, %{author: "llm"})

    assert Node.eq(cs.doc, doc_llm)
    assert is_list(cs.changes) and cs.changes != []
    simplified = simplify_changeset!(cs)
    changes = if is_list(simplified), do: simplified, else: simplified.changes
    assert changes != []

    # Start AI stream cursor right before final "." in " — status: ."
    stream_pos = t_tag!(built_llm, "a")
    cursor0 = cursor_new!(diff_tr.doc, stream_pos)

    # Concurrent human edit prepends "🚀 " at start of paragraph
    para_start = find_text_pos!(diff_tr.doc, "Final spec")

    human_tr =
      Transform.new(diff_tr.doc) |> Transform.insert(para_start, Schema.text(schema, "🚀 "))

    mapped_cursor = cursor_map!(cursor0, human_tr.mapping)

    {final_doc, _cursor_end} =
      Enum.reduce(["read", "y!"], {human_tr.doc, mapped_cursor}, fn chunk,
                                                                    {cur_doc, cur_cursor} ->
        case cursor_insert!(cur_cursor, cur_doc, chunk) do
          {:ok, %Transform{} = tr, next_c} -> {tr.doc, next_c}
          {%Transform{} = tr, next_c} -> {tr.doc, next_c}
          {next_d, next_c, _steps} -> {next_d, next_c}
          %{doc: next_d, cursor: next_c} -> {next_d, next_c}
        end
      end)

    E2EHelper.assert_valid_doc!(final_doc)
    assert Node.text_content(final_doc) =~ "🚀 Final spec for @alice at docs — status: ready!."

    # Extract TOC, links, mentions & plain-text stats
    [toc_h1] = extract_toc!(final_doc)
    assert get_field(toc_h1, [:text, "text"]) == "Project Plan v2"

    [link_entry] = extract_links!(final_doc)
    assert get_field(link_entry, [:href, "href"]) == "https://elixir-lang.org"
    l_from = get_field(link_entry, [:from, :pos, "from", "pos"])
    l_to = get_field(link_entry, [:to, "to"])
    assert Node.text_between(final_doc, l_from, l_to) == "docs"

    [mention_entry] = extract_mentions!(final_doc)
    assert get_field(mention_entry, [:id, "id"]) == "u1"
    assert get_field(mention_entry, [:label, "label"]) == "@alice"
    assert text_word_count!(final_doc) >= 9

    # Export clean HTML, HEEx, and Markdown
    html = html_to_html!(final_doc)
    heex = html_to_heex!(final_doc)
    md = md_serialize!(final_doc, schema)

    assert html =~ "<h1" and html =~ "Project Plan v2"
    assert html =~ "https://elixir-lang.org"
    assert heex =~ "Project Plan v2"
    assert md =~ "# Project Plan v2"
    assert md =~ "[docs](https://elixir-lang.org"
    E2EHelper.assert_valid_doc!(md_parse!(schema, md))
  end

  @tag :m4
  @tag :m5
  @tag :requires_ecto
  test "Workflow 3: Legacy ragged table + nested list -> Migration upcast -> fix_tables -> Schema.List -> Ecto persistence" do
    schema = table_list_schema()
    list_item = Schema.node_type(schema, "list_item")

    # Legacy v1 JSON with deprecated node/mark names and ragged table (row 1 has rowspan=4 & 2 cols, row 2 has 1 col)
    legacy_json = %{
      "type" => "doc",
      "content" => [
        %{
          "type" => "table",
          "content" => [
            %{
              "type" => "table_row",
              "content" => [
                %{
                  "type" => "legacy_cell",
                  "attrs" => %{"colspan" => 1, "rowspan" => 4},
                  "content" => [
                    %{
                      "type" => "legacy_ul",
                      "content" => [
                        %{
                          "type" => "list_item",
                          "content" => [
                            %{
                              "type" => "paragraph",
                              "content" => [
                                %{
                                  "type" => "text",
                                  "text" => "TaskA TaskB",
                                  "marks" => [%{"type" => "bold"}]
                                }
                              ]
                            }
                          ]
                        }
                      ]
                    }
                  ]
                },
                %{
                  "type" => "legacy_cell",
                  "content" => [
                    %{
                      "type" => "paragraph",
                      "content" => [%{"type" => "text", "text" => "Owner"}]
                    }
                  ]
                }
              ]
            },
            %{
              "type" => "table_row",
              "content" => [
                %{
                  "type" => "legacy_cell",
                  "content" => [
                    %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => "R2C2"}]}
                  ]
                }
              ]
            }
          ]
        }
      ]
    }

    upcasters = [
      fn json ->
        transform_nodes(json, fn
          %{"type" => "legacy_cell"} = n -> %{n | "type" => "table_cell"}
          %{"type" => "legacy_ul"} = n -> %{n | "type" => "bullet_list"}
          other -> other
        end)
      end,
      fn json ->
        transform_marks(json, fn
          %{"type" => "bold"} = m -> %{m | "type" => "strong"}
          other -> other
        end)
      end
    ]

    assert {:ok, migrated} = run_migration!(legacy_json, upcasters, schema)

    migrated_doc =
      case migrated do
        %Node{} = d -> d
        map when is_map(map) -> E2EHelper.doc_from_json!(schema, map)
      end

    # Repair ragged table via fix_tables
    fixed_doc = call_fix_tables!(migrated_doc)
    E2EHelper.assert_valid_doc!(fixed_doc)

    fixed_map = get_table_map!(Node.child(fixed_doc, 0))
    assert fixed_map.width == 2
    assert fixed_map.height == 2
    assert Map.get(fixed_map, :problems, []) in [nil, []]

    # Split and sink nested list item inside cell (0,0)
    split_pos = find_text_pos!(fixed_doc, "TaskB")
    tr1 = Transform.new(fixed_doc) |> call_split_list_item!(split_pos, list_item)
    E2EHelper.assert_valid_doc!(tr1.doc)

    pos_b = find_text_pos!(tr1.doc, "TaskB")
    tr2 = tr1 |> call_sink_list_item!(pos_b, list_item)
    E2EHelper.assert_valid_doc!(tr2.doc)

    # Persist through Ecto.Schema, Ecto.Validators, and Ecto.Type JSON wire roundtrip
    ecto_mod = compile_ecto_schema_module!(schema)
    params = ecto_init(schema)
    final_json = Node.to_json(tr2.doc)

    cs =
      apply(Ecto.Changeset, :cast, [struct(ecto_mod), %{"content" => final_json}, [:content]])
      |> apply_doc_validator(:content, schema)

    assert cs.valid? == true
    assert cs.errors == []

    applied = apply(Ecto.Changeset, :apply_changes, [cs])
    assert {:ok, dumped} = ecto_dump(applied.content, params)
    wire = dumped |> JSON.encode!() |> JSON.decode!()
    assert {:ok, %Node{} = reloaded} = ecto_load(wire, params)
    assert {:ok, %Node{} = recast} = ecto_cast(wire, params)

    E2EHelper.assert_valid_doc!(reloaded)
    assert Node.eq(reloaded, tr2.doc)
    assert Node.eq(recast, tr2.doc)
  end

  @tag :m1_fix
  @tag :m2
  @tag :m3
  test "Workflow 4: Untrusted external input sanitization & Authority DoS/wire security gauntlet" do
    schema = E2EHelper.basic_schema()

    hostile_html =
      "<script>alert(1)</script>" <>
        "<svg onload=\"alert(2)\"><script>evil()</script></svg>" <>
        "<h1>Report &amp; Audit</h1>" <>
        "<p><img src=\"https://example.com/ok.png\" onerror=\"alert(3)\" alt=\"a&quot;b\"> " <>
        "<a href=\"java&#x09;script:alert(4)\">bad1</a> " <>
        "<a href=\"data:text/html,&lt;script&gt;alert(5)&lt;/script&gt;\">bad2</a> " <>
        "<a href=\"https://elixir-lang.org?x=1&amp;y=2\" title=\"'quote' &lt;tag&gt;\">safe</a></p>"

    sanitized_doc = html_parse!(schema, hostile_html)
    E2EHelper.assert_valid_doc!(sanitized_doc)

    rendered_html = html_to_html!(sanitized_doc)
    rendered_heex = html_to_heex!(sanitized_doc)

    for out <- [rendered_html, rendered_heex] do
      lower = String.downcase(out)
      refute String.contains?(lower, "<script")
      refute String.contains?(lower, "<svg")
      refute String.contains?(lower, "javascript:")
      refute String.contains?(lower, "data:text/html")
      refute Regex.match?(~r/\bon[a-z]+\s*=/i, out)
      assert String.contains?(out, "https://elixir-lang.org")
      assert String.contains?(out, "&amp;")
    end

    # Feed malicious Slice/Step JSON and DoS payloads into guarded Authority.Server
    doc0 =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "heading", %{"level" => 1}, [Schema.text(schema, "Base")]),
        Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Body")])
      ])

    server =
      start_supervised!(
        {Server,
         schema: schema,
         doc: doc0,
         max_steps_per_batch: 2,
         max_step_bytes: 2_048,
         before_receive: fn ctx ->
           cid = if is_map(ctx), do: Map.get(ctx, :client_id), else: ctx
           if cid == "trusted", do: :ok, else: {:error, :unauthorized}
         end}
      )

    assert :ok = Server.subscribe(server)

    # Safe decode rejects malformed JSON without raising
    assert {:error, _} = E2EHelper.call_or_fail!(Node, :decode, [schema, %{"type" => "bogus"}])
    assert {:error, _} = E2EHelper.call_or_fail!(Slice, :decode, [schema, %{"openStart" => -1}])

    # 1. Unauthorized client blocked
    safe_step_json =
      Step.to_json(
        ReplaceStep.new(11, 11, Slice.new(Fragment.from(Schema.text(schema, "!")), 0, 0))
      )

    assert {:error, :unauthorized} =
             Server.receive_steps(server, "attacker", 0, [safe_step_json])

    # 2. Batch limit & byte limit enforced
    assert {:error, :batch_too_large} =
             Server.receive_steps(server, "trusted", 0, [
               safe_step_json,
               safe_step_json,
               safe_step_json
             ])

    oversized_step = %{
      "stepType" => "replace",
      "from" => 11,
      "to" => 11,
      "slice" => %{"content" => [%{"type" => "text", "text" => String.duplicate("A", 3_000)}]}
    }

    assert {:error, size_err} = Server.receive_steps(server, "trusted", 0, [oversized_step])
    assert size_err in [:step_too_large, :payload_too_large, :batch_too_large]

    # 3. Corrupted Slice hierarchy, duplicate marks, and invalid AttrStep type rejected
    malicious_steps = [
      %{
        "stepType" => "replace",
        "from" => 0,
        "to" => 0,
        "slice" => %{
          "content" => [%{"type" => "paragraph", "content" => [%{"type" => "paragraph"}]}]
        }
      },
      %{
        "stepType" => "replace",
        "from" => 11,
        "to" => 11,
        "slice" => %{
          "content" => [
            %{
              "type" => "text",
              "text" => "dup",
              "marks" => [%{"type" => "em"}, %{"type" => "em"}]
            }
          ]
        }
      },
      %{"stepType" => "attr", "pos" => 0, "attr" => "level", "value" => "not_a_number"}
    ]

    for bad_step <- malicious_steps do
      assert {:error, reason, _} = Server.receive_steps(server, "trusted", 0, [bad_step])
      assert reason in [:invalid_step, :step_failed]
    end

    assert Server.get_version(server) == 0
    refute_receive {:authority_update, _}, 50

    # 4. Valid step derived from sanitized HTML succeeds
    sanitized_p =
      0..(Node.child_count(sanitized_doc) - 1)
      |> Enum.map(&Node.child(sanitized_doc, &1))
      |> Enum.find(&(&1.type.name == "paragraph"))

    assert %Node{type: %{name: "paragraph"}} = sanitized_p
    sanitized_step = ReplaceStep.new(6, 12, Slice.new(Fragment.from(sanitized_p), 0, 0))
    assert {:ok, 1} = Server.receive_steps(server, "trusted", 0, [Step.to_json(sanitized_step)])
    assert_receive {:authority_update, %{version: 1}}, 500

    {final_json, 1} = Server.get_doc(server)

    assert {:ok, %Node{} = final_doc} =
             E2EHelper.call_or_fail!(Node, :decode, [schema, final_json])

    assert :ok == Node.check(final_doc)
    refute Node.text_content(final_doc) =~ "alert("
  end

  @tag :m3
  @tag :m4
  test "Workflow 5: UTF-16 emoji/CJK Search & Replace -> Extract offsets -> HTML & Markdown roundtrip" do
    schema = mention_rich_schema()
    em = Schema.mark(schema, "em")
    strong = Schema.mark(schema, "strong")

    link =
      Schema.mark(schema, "link", %{"href" => "https://elixir-lang.org", "title" => "Elixir"})

    doc0 =
      Schema.node(schema, "doc", nil, [
        Schema.node(schema, "heading", %{"level" => 1}, [
          Schema.text(schema, "😀 Guide 中文")
        ]),
        Schema.node(schema, "paragraph", nil, [
          Schema.text(schema, "🚀 legacy "),
          Schema.text(schema, "term", [em]),
          Schema.text(schema, " 中文 "),
          Schema.text(schema, "Elixir", [link, strong]),
          Schema.text(schema, " "),
          Schema.node(schema, "mention", %{"id" => "u9", "label" => "@bob"}),
          Schema.text(schema, " term end")
        ])
      ])

    E2EHelper.assert_valid_doc!(doc0)

    matches = run_search!(doc0, ~r/\bterm\b/, regexp: true)
    assert length(matches) == 2

    for m <- matches do
      assert Node.text_between(doc0, m.from, m.to) == "term"
    end

    # Track link bounds across replace_all
    [link_before] = extract_links!(doc0)
    l_from0 = get_field(link_before, [:from, :pos, "from", "pos"])
    l_to0 = get_field(link_before, [:to, "to"])
    assert Node.text_between(doc0, l_from0, l_to0) == "Elixir"

    tr = Transform.new(doc0) |> run_replace_all!(~r/\bterm\b/, "TOKEN_🎉", regexp: true)
    E2EHelper.assert_valid_doc!(tr.doc)

    # Verify Extract TOC, links, mentions match UTF-16 ResolvedPos offsets after search/replace
    [toc_item] = extract_toc!(tr.doc)
    assert get_field(toc_item, [:level, "level"]) == 1
    assert get_field(toc_item, [:text, "text"]) == "😀 Guide 中文"

    [link_after] = extract_links!(tr.doc)
    l_from1 = get_field(link_after, [:from, :pos, "from", "pos"])
    l_to1 = get_field(link_after, [:to, "to"])
    assert l_from1 == Mapping.map(tr.mapping, l_from0)
    assert l_to1 == Mapping.map(tr.mapping, l_to0)
    assert Node.text_between(tr.doc, l_from1, l_to1) == "Elixir"

    # Verify ResolvedPos at l_from1 resolves inside paragraph and carries link+strong marks
    rpos = Node.resolve(tr.doc, l_from1)
    assert ProsemirrorEx.Model.ResolvedPos.parent(rpos).type.name == "paragraph"
    assert Node.range_has_mark(tr.doc, l_from1, l_to1, schema.marks["link"])

    [mention_after] = extract_mentions!(tr.doc)
    assert get_field(mention_after, [:id, "id"]) == "u9"
    assert get_field(mention_after, [:label, "label"]) == "@bob"

    plain = text_plain!(tr.doc)
    assert plain =~ "😀 Guide 中文"
    assert plain =~ "TOKEN_🎉"
    assert plain =~ "@bob"

    # HTML & Markdown round-trips on standard list_schema projection of the updated doc
    std_schema = E2EHelper.list_schema()
    std_doc = md_parse!(std_schema, md_serialize!(tr.doc, schema))
    E2EHelper.assert_valid_doc!(std_doc)
    assert Node.text_content(std_doc) =~ "TOKEN_🎉"
    assert Node.text_content(std_doc) =~ "中文"

    html = html_to_html!(std_doc)
    from_html = html_parse!(std_schema, html)
    E2EHelper.assert_valid_doc!(from_html)
    assert Node.eq(std_doc, from_html)
  end

  @tag :m2
  @tag :m3
  test "Workflow 6: Tiptap + Builder authoring -> Authority.Store warm hydration -> OTP idle/hibernation lifecycle" do
    # Build extended Tiptap schema via OrderedMap + Tiptap nodes/marks
    nodes_om = om_from!(tiptap_nodes!())
    marks_om = om_from!(tiptap_marks!())
    schema = Schema.new(%{"nodes" => om_to_list!(nodes_om), "marks" => om_to_list!(marks_om)})

    bold_name = find_type_name!(schema.marks, ["bold", "strong"])
    ul_name = find_type_name!(schema.nodes, ["bulletList", "bullet_list"])
    li_name = find_type_name!(schema.nodes, ["listItem", "list_item"])

    doc0 =
      b_node!(schema, "doc", nil, [
        b_node!(schema, "heading", %{"level" => 1}, ["Tiptap Store Doc"]),
        b_node!(schema, "paragraph", nil, [
          b_mark!(schema, bold_name, nil, ["Initial"])
        ]),
        b_node!(schema, ul_name, nil, [
          b_node!(schema, li_name, nil, [
            b_node!(schema, "paragraph", nil, ["Item 1"])
          ])
        ])
      ])
      |> t_node!()

    E2EHelper.assert_valid_doc!(doc0)

    {:ok, agent} = Agent.start_link(fn -> nil end)
    on_exit(fn -> if Process.alive?(agent), do: Agent.stop(agent) end)
    store = compile_test_store!(agent)

    # Start supervised Authority.Server with Store, idle_timeout, and hibernate_after
    {:ok, sup} =
      Supervisor.start_link(
        [
          {Server,
           schema: schema,
           doc: doc0,
           store: store,
           idle_timeout: 250,
           hibernate_after: 20,
           id: :wf6_srv}
        ],
        strategy: :one_for_one
      )

    on_exit(fn -> if Process.alive?(sup), do: Supervisor.stop(sup) end)

    [{:wf6_srv, pid1, :worker, [Server]}] = Supervisor.which_children(sup)

    # Apply step 1 -> wait for hibernation -> wake via Server.transform
    ins_pos = find_text_pos!(doc0, "Initial") + 7

    s1 =
      ReplaceStep.new(ins_pos, ins_pos, Slice.new(Fragment.from(Schema.text(schema, "!")), 0, 0))

    assert {:ok, 1} = Server.receive_steps(pid1, "c1", 0, [Step.to_json(s1)])

    assert wait_until(
             fn ->
               Process.alive?(pid1) and
                 Process.info(pid1, :current_function) in [
                   {:current_function, {:erlang, :hibernate, 3}},
                   {:current_function, {:gen_server, :loop_hibernate, 4}}
                 ]
             end,
             600
           )

    tr_res =
      server_transform!(pid1, "c2", fn cur_doc ->
        pos = find_text_pos!(cur_doc, "Item 1") + 6
        Transform.new(cur_doc) |> Transform.insert(pos, Schema.text(schema, " done"))
      end)

    assert match?({:ok, 2}, tr_res) or match?({:ok, 2, _}, tr_res)
    {expected_json, 2} = Server.get_doc(pid1)

    # Let idle_timeout exit :normal and verify :transient Supervisor does NOT restart it
    ref = Process.monitor(pid1)
    assert_receive {:DOWN, ^ref, :process, ^pid1, :normal}, 800

    assert wait_until(
             fn ->
               match?([{:wf6_srv, :undefined, :worker, [Server]}], Supervisor.which_children(sup))
             end,
             600
           )

    # Hydrate fresh Authority.Server from Store and verify full continuity
    pid2 = start_supervised!({Server, schema: schema, store: store}, id: :wf6_restored)
    assert {^expected_json, 2} = Server.get_doc(pid2)
    assert Server.get_version(pid2) == 2

    if Server.first_version(pid2) == 0 do
      assert {:ok, [_s1, _s2], ["c1", "c2"]} = Server.steps_since(pid2, 0)
    end

    tr_res2 =
      server_transform!(pid2, "c3", fn cur_doc ->
        pos = find_text_pos!(cur_doc, "done") + 4
        Transform.new(cur_doc) |> Transform.insert(pos, Schema.text(schema, "!"))
      end)

    assert match?({:ok, 3}, tr_res2) or match?({:ok, 3, _}, tr_res2)
    {final_json, 3} = Server.get_doc(pid2)
    final_doc = E2EHelper.doc_from_json!(schema, final_json)
    E2EHelper.assert_valid_doc!(final_doc)
    refute t_eq!(final_doc, doc0)
    assert t_eq!(final_doc, Node.from_json(schema, final_json))
    assert Node.text_content(final_doc) =~ "Initial!"
    assert Node.text_content(final_doc) =~ "Item 1 done!"
  end
end
