defmodule ProsemirrorEx.Model.DecodeValidateTest do
  use ExUnit.Case, async: true

  alias ProsemirrorEx.Model.{
    ContentMatch,
    Fragment,
    Mark,
    MarkType,
    Node,
    NodeType,
    Schema,
    Slice
  }

  alias ProsemirrorEx.Schema.{Basic, List}

  describe "Node.decode/2 and Node.validate/1" do
    test "decodes valid node JSON and rejects malformed input without raising" do
      schema = Basic.schema()

      valid_json = %{
        "type" => "paragraph",
        "content" => [%{"type" => "text", "text" => "hello"}]
      }

      assert {:ok, %Node{} = node} = Node.decode(schema, valid_json)
      assert {:ok, ^node} = Node.validate(node)

      assert {:error, _} = Node.decode(schema, %{"type" => "unknown"})

      assert {:error, _} =
               Node.decode(schema, %{
                 "type" => "paragraph",
                 "content" => [%{"type" => "paragraph"}]
               })

      assert {:error, _} = Node.decode(:not_a_schema, valid_json)
    end

    test "Node.validate/1 catches manually constructed invalid nodes" do
      schema = Basic.schema()
      bad_bq = NodeType.create(schema.nodes["blockquote"], nil, [])
      assert {:error, _} = Node.validate(bad_bq)
      assert {:error, _} = Node.validate(:not_a_node)
    end
  end

  describe "Slice.decode/2,3" do
    test "decodes valid slices and rejects invalid slices without raising" do
      schema = Basic.schema()

      assert {:ok, %Slice{} = empty_slice} = Slice.decode(schema, nil)
      assert Slice.eq(empty_slice, Slice.empty())

      valid_open = %{
        "content" => [
          %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => "hi"}]}
        ],
        "openStart" => 1,
        "openEnd" => 1
      }

      assert {:ok, %Slice{open_start: 1, open_end: 1}} = Slice.decode(schema, valid_open)

      wrapper = %{"content" => [%{"type" => "blockquote"}]}
      assert {:error, _} = Slice.decode(schema, wrapper)
      assert {:ok, %Slice{}} = Slice.decode(schema, wrapper, insert: 1)
      assert {:error, _} = Slice.decode(schema, %{"openStart" => -1})
      assert {:error, _} = Slice.decode(:not_a_schema, valid_open)
    end

    test "validates :insert bounds and type across nil, empty map, and non-empty slices" do
      schema = Basic.schema()

      p_slice = %{
        "content" => [
          %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => "hi"}]}
        ]
      }

      # Valid boundaries: 0, Slice.size(slice), and nil/%{} with insert: 0
      assert {:ok, %Slice{}} = Slice.decode(schema, p_slice, insert: 0)
      assert {:ok, %Slice{}} = Slice.decode(schema, p_slice, insert: 4)
      assert {:ok, %Slice{}} = Slice.decode(schema, nil, insert: 0)
      assert {:ok, %Slice{}} = Slice.decode(schema, %{}, insert: 0)

      # Invalid :insert values (negative, out-of-bounds, non-integer)
      for bad_insert <- [-1, 5, 99, :bad, "1", 1.5] do
        assert {:error, _} = Slice.decode(schema, p_slice, insert: bad_insert)
        assert_raise ArgumentError, fn -> Slice.from_json(schema, p_slice, insert: bad_insert) end
      end

      for bad_empty_insert <- [-1, 1, :bad, "0"] do
        assert {:error, _} = Slice.decode(schema, nil, insert: bad_empty_insert)
        assert {:error, _} = Slice.decode(schema, %{}, insert: bad_empty_insert)

        assert_raise ArgumentError, fn ->
          Slice.from_json(schema, nil, insert: bad_empty_insert)
        end

        assert_raise ArgumentError, fn ->
          Slice.from_json(schema, %{}, insert: bad_empty_insert)
        end
      end
    end
  end

  describe "Fragment.decode/2" do
    test "decodes valid fragments and rejects malformed input without raising" do
      schema = Basic.schema()

      assert {:ok, %Fragment{size: 0}} = Fragment.decode(schema, nil)

      assert {:ok, %Fragment{} = frag} =
               Fragment.decode(schema, [
                 %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => "ok"}]}
               ])

      assert Fragment.size(frag) == 4
      assert {:error, _} = Fragment.decode(schema, "not a list")
      assert {:error, _} = Fragment.decode(schema, [%{"type" => "missing"}])
      assert {:error, _} = Fragment.decode(:not_a_schema, [])
    end
  end

  describe "Mark.decode/2" do
    test "decodes valid marks and rejects invalid marks without raising" do
      schema = Basic.schema()

      assert {:ok, %Mark{type: %{name: "em"}}} = Mark.decode(schema, %{"type" => "em"})

      assert {:ok, %Mark{attrs: %{"href" => "https://example.com"}}} =
               Mark.decode(schema, %{
                 "type" => "link",
                 "attrs" => %{"href" => "https://example.com"}
               })

      assert {:error, _} = Mark.decode(schema, %{"type" => "link"})
      assert {:error, _} = Mark.decode(schema, %{"type" => "link", "attrs" => %{"href" => 123}})
      assert {:error, _} = Mark.decode(schema, %{"type" => "unknown"})
      assert {:error, _} = Mark.decode(:not_a_schema, %{"type" => "em"})
    end
  end

  describe "Schema.validate/1" do
    test "validates compiled schemas and raw specs safely" do
      schema = Basic.schema()
      assert {:ok, ^schema} = Schema.validate(schema)

      assert {:ok, %Schema{}} =
               Schema.validate(%{
                 "nodes" => Basic.nodes(),
                 "marks" => Basic.marks()
               })

      assert {:error, _} = Schema.validate(%{"nodes" => [{"doc", %{"content" => "paragraph+"}}]})
      assert {:error, _} = Schema.validate(%{schema | nodes: Map.delete(schema.nodes, "text")})
      assert {:error, _} = Schema.validate(%{schema | top_node_type: nil})
      assert {:error, _} = Schema.validate(:invalid)
    end

    test "validates doc.type.schema and hydrated_node.type.schema, and rejects malformed structs or unresolvable DFAs without raising" do
      list_schema =
        Schema.new(%{
          "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
          "marks" => Basic.marks()
        })

      doc =
        Schema.node(list_schema, "doc", nil, [
          Schema.node(list_schema, "paragraph", nil, [Schema.text(list_schema, "hi")])
        ])

      assert {:ok, _} = Schema.validate(doc.type.schema)

      {bq_edge, _} = ContentMatch.edge(doc.type.content_match, 1)
      assert Schema.valid_node_type_fields?(bq_edge.name, bq_edge)

      assert %Schema{top_node_type: nil, nodes: %{"text" => %NodeType{name: "text"}}} =
               bq_edge.schema

      %Schema{} = basic = Basic.schema()

      # Malformed nodes/marks/top_node_type/linebreak_replacement
      assert {:error, _} = Schema.validate(%Schema{basic | nodes: %{"text" => nil}})
      assert {:error, _} = Schema.validate(%Schema{basic | nodes: %{"text" => :bad}})
      assert {:error, _} = Schema.validate(%Schema{basic | nodes: %{"text" => %{}}})
      assert {:error, _} = Schema.validate(%Schema{basic | nodes: %ContentMatch{}})
      assert {:error, _} = Schema.validate(%Schema{basic | marks: nil})
      assert {:error, _} = Schema.validate(%Schema{basic | marks: %NodeType{}})

      assert {:error, _} =
               Schema.validate(%Schema{basic | marks: Map.put(basic.marks, "em", :bad)})

      assert {:error, _} = Schema.validate(%Schema{basic | top_node_type: :bad})

      assert {:error, _} =
               Schema.validate(%Schema{
                 basic
                 | top_node_type: %{basic.top_node_type | content_match: nil}
               })

      assert {:error, _} = Schema.validate(%Schema{basic | linebreak_replacement: :bad})

      assert {:error, _} =
               Schema.validate(%Schema{
                 basic
                 | linebreak_replacement: %NodeType{name: "nonexistent"}
               })

      # Nil content_match and unresolvable/corrupted ContentMatch DFAs
      nil_cm_p = %{basic.nodes["paragraph"] | content_match: nil}

      assert {:error, _} =
               Schema.validate(%{basic | nodes: Map.put(basic.nodes, "paragraph", nil_cm_p)})

      unresolvable_bq = %{
        basic.nodes["blockquote"]
        | content_match: %{
            basic.nodes["blockquote"].content_match
            | node_types: nil,
              schema_meta: nil
          }
      }

      assert {:error, _} =
               Schema.validate(%{
                 basic
                 | nodes: Map.put(basic.nodes, "blockquote", unresolvable_bq)
               })

      corrupt_packed_bq = %{
        basic.nodes["blockquote"]
        | content_match: %{
            basic.nodes["blockquote"].content_match
            | node_types: nil,
              schema_meta: {:packed, <<1, 2, 3>>}
          }
      }

      assert {:error, _} =
               Schema.validate(%{
                 basic
                 | nodes: Map.put(basic.nodes, "blockquote", corrupt_packed_bq)
               })

      corrupt_states_bq = %{
        basic.nodes["blockquote"]
        | content_match: %{basic.nodes["blockquote"].content_match | states: %{0 => :bad}}
      }

      assert {:error, _} =
               Schema.validate(%{
                 basic
                 | nodes: Map.put(basic.nodes, "blockquote", corrupt_states_bq)
               })
    end

    test "rejects crafted {:schema_data, ...} malformed entries, indices, flags, attrs, marks, and lbr without raising" do
      min_s = Schema.new(%{"nodes" => [{"doc", %{"content" => "text*"}}, {"text", %{}}]})
      %ContentMatch{} = base_doc_cm = min_s.nodes["doc"].content_match
      %NodeType{} = base_top_nt = min_s.top_node_type

      # Valid baseline entries:
      # doc (flags=25: block+inline_content+textblock, cm_idx=0)
      # text (flags=102: text+inline+leaf+atom, cm_idx=nil)
      valid_doc_entry = {"doc", %{"content" => "text*"}, nil, :all, 25, 0}
      valid_text_entry = {"text", %{}, nil, nil, 102, nil}
      valid_nodes = {valid_doc_entry, valid_text_entry}
      valid_cms = {{0, [{0, true, [{1, 0}]}]}}

      put_schema_data = fn data ->
        bad_cm = %ContentMatch{base_doc_cm | schema_meta: data}
        bad_top = %NodeType{base_top_nt | content_match: bad_cm}

        %Schema{
          min_s
          | nodes: Map.put(min_s.nodes, "doc", bad_top),
            top_node_type: bad_top
        }
      end

      # Sanity check: valid {:schema_data, ...} passes
      assert {:ok, _} =
               Schema.validate(
                 put_schema_data.({:schema_data, valid_nodes, valid_cms, [], "doc", nil})
               )

      invalid_schema_data = [
        # Out-of-bounds n_idx in cms_tuple
        {:schema_data, valid_nodes, {{0, [{0, true, [{99, 0}]}]}}, [], "doc", nil},
        # Invalid target state tid / start_id / empty states
        {:schema_data, valid_nodes, {{0, [{0, true, [{1, 99}]}]}}, [], "doc", nil},
        {:schema_data, valid_nodes, {{5, [{0, true, [{1, 0}]}]}}, [], "doc", nil},
        {:schema_data, valid_nodes, {{0, []}}, [], "doc", nil},
        {:schema_data, valid_nodes, {{:bad_cm_entry}}, [], "doc", nil},
        # Out-of-bounds cm_idx on node entry
        {:schema_data, {{"doc", %{}, nil, :all, 25, 9}, valid_text_entry}, valid_cms, [], "doc",
         nil},
        # Non-leaf with nil cm_idx or leaf with integer cm_idx
        {:schema_data, {{"doc", %{}, nil, :all, 25, nil}, valid_text_entry}, valid_cms, [], "doc",
         nil},
        {:schema_data, {valid_doc_entry, {"text", %{}, nil, nil, 102, 0}}, valid_cms, [], "doc",
         nil},
        # Missing "text" node
        {:schema_data, {valid_doc_entry}, {{0, [{0, true, [{0, 0}]}]}}, [], "doc", nil},
        # Text node with attrs or wrong flags
        {:schema_data, {valid_doc_entry, {"text", %{}, [{"a", true, 1, nil}], nil, 102, nil}},
         valid_cms, [], "doc", nil},
        {:schema_data, {valid_doc_entry, {"text", %{}, nil, nil, 101, nil}}, valid_cms, [], "doc",
         nil},
        # Duplicate node names
        {:schema_data, {valid_doc_entry, valid_text_entry, valid_text_entry}, valid_cms, [],
         "doc", nil},
        # Invalid top_name ("text" or missing)
        {:schema_data, valid_nodes, valid_cms, [], "text", nil},
        {:schema_data, valid_nodes, valid_cms, [], "ghost", nil},
        # Invalid lbr_name ("text", missing, or non-inline/block node)
        {:schema_data, valid_nodes, valid_cms, [], "doc", "text"},
        {:schema_data, valid_nodes, valid_cms, [], "doc", "ghost"},
        {:schema_data, valid_nodes, valid_cms, [], "doc", "doc"},
        # Invalid marks list / ghost mark reference in node mark_set
        {:schema_data, valid_nodes, valid_cms, [:bad_mark], "doc", nil},
        {:schema_data, {{"doc", %{}, nil, ["ghost"], 25, 0}, valid_text_entry}, valid_cms, [],
         "doc", nil},
        # Invalid attr validate arity / inconsistent has_required_attrs bit
        {:schema_data,
         {{"doc", %{}, [{"a", true, 1, fn a, b -> a + b end}], :all, 25, 0}, valid_text_entry},
         valid_cms, [], "doc", nil},
        {:schema_data, {{"doc", %{}, [{"a", true, 1, nil}], :all, 153, 0}, valid_text_entry},
         valid_cms, [], "doc", nil},
        # Non-tuple nodes or bad spec struct
        {:schema_data, [valid_doc_entry], valid_cms, [], "doc", nil},
        {:schema_data, {{"doc", %NodeType{}, nil, :all, 25, 0}, valid_text_entry}, valid_cms, [],
         "doc", nil}
      ]

      for bad_data <- invalid_schema_data do
        assert {:error, _} = Schema.validate(put_schema_data.(bad_data))
      end
    end

    test "rejects crafted {:packed, bin} cms_tuple/marks errors and improper lists without raising" do
      min_s = Schema.new(%{"nodes" => [{"doc", %{"content" => "text*"}}, {"text", %{}}]})
      base_nodes = [{"doc", %{"content" => "text*"}}, {"text", %{}}]

      %ContentMatch{} = base_doc_cm = min_s.nodes["doc"].content_match
      %NodeType{} = base_top_nt = min_s.top_node_type

      put_packed = fn payload ->
        bin = :erlang.term_to_binary(payload)
        bad_cm = %ContentMatch{base_doc_cm | schema_meta: {:packed, bin}}
        bad_top = %NodeType{base_top_nt | content_match: bad_cm}

        %Schema{
          min_s
          | nodes: Map.put(min_s.nodes, "doc", bad_top),
            top_node_type: bad_top
        }
      end

      # Out-of-bounds n_idx (99) in cms_tuple
      assert {:error, _} =
               Schema.validate(
                 put_packed.({{{0, [{0, true, [{99, 0}]}]}}, [0, nil], %{"nodes" => base_nodes}})
               )

      # Malformed cms_tuple entry {:bad_cm_entry}
      assert {:error, _} =
               Schema.validate(
                 put_packed.({{{:bad_cm_entry}}, [0, nil], %{"nodes" => base_nodes}})
               )

      # Invalid tid in cms_tuple (target state 99 missing)
      assert {:error, _} =
               Schema.validate(
                 put_packed.({{{0, [{0, true, [{1, 99}]}]}}, [0, nil], %{"nodes" => base_nodes}})
               )

      # Invalid start_id in cms_tuple (start state 5 missing)
      assert {:error, _} =
               Schema.validate(
                 put_packed.({{{5, [{0, true, [{1, 0}]}]}}, [0, nil], %{"nodes" => base_nodes}})
               )

      # Empty compact_states and improper compact_states in cms_tuple
      assert {:error, _} =
               Schema.validate(put_packed.({{{0, []}}, [0, nil], %{"nodes" => base_nodes}}))

      assert {:error, _} =
               Schema.validate(
                 put_packed.(
                   {{{0, [{0, true, [{1, 0}]} | :bad]}}, [0, nil], %{"nodes" => base_nodes}}
                 )
               )

      # Invalid marks list in packed spec (non-pair, struct spec, improper list)
      assert {:error, _} =
               Schema.validate(
                 put_packed.(
                   {{{0, [{0, true, [{1, 0}]}]}}, [0, nil],
                    %{"nodes" => base_nodes, "marks" => [:bad_mark]}}
                 )
               )

      assert {:error, _} =
               Schema.validate(
                 put_packed.(
                   {{{0, [{0, true, [{1, 0}]}]}}, [0, nil],
                    %{"nodes" => base_nodes, "marks" => [{"em", %NodeType{}}]}}
                 )
               )

      assert {:error, _} =
               Schema.validate(
                 put_packed.(
                   {{{0, [{0, true, [{1, 0}]}]}}, [0, nil],
                    %{"nodes" => base_nodes, "marks" => [{"em", %{}} | :bad]}}
                 )
               )

      # Struct node spec in packed nodes_list
      assert {:error, _} =
               Schema.validate(
                 put_packed.(
                   {{{0, [{0, true, [{1, 0}]}]}}, [0, nil],
                    %{"nodes" => [{"doc", %NodeType{}}, {"text", %{}}]}}
                 )
               )

      # Empty edges with invalid packed binary
      empty_edges_bad_packed = %ContentMatch{
        base_doc_cm
        | states: %{0 => %{valid_end: true, edges: []}},
          schema_meta: {:packed, <<1, 2, 3>>}
      }

      %NodeType{} = min_doc_nt = min_s.nodes["doc"]

      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | nodes:
                     Map.put(min_s.nodes, "doc", %NodeType{
                       min_doc_nt
                       | content_match: empty_edges_bad_packed
                     })
               })

      # Improper lists in state.edges, cm.next, and state.wrap_cache
      %Schema{} = basic = Basic.schema()
      %NodeType{} = basic_doc_nt = basic.nodes["doc"]
      %ContentMatch{} = basic_doc_cm = basic_doc_nt.content_match

      bad_edges_cm = %ContentMatch{
        basic_doc_cm
        | states: %{0 => %{valid_end: true, edges: [{"text", 0} | :bad]}}
      }

      assert {:error, _} =
               Schema.validate(%Schema{
                 basic
                 | nodes:
                     Map.put(basic.nodes, "doc", %NodeType{
                       basic_doc_nt
                       | content_match: bad_edges_cm
                     })
               })

      bad_next_cm = %ContentMatch{
        states: nil,
        next: [{basic.nodes["text"], ContentMatch.empty()} | :bad]
      }

      assert {:error, _} =
               Schema.validate(%Schema{
                 basic
                 | nodes:
                     Map.put(basic.nodes, "doc", %NodeType{
                       basic_doc_nt
                       | content_match: bad_next_cm
                     })
               })

      bad_wc_cm = %ContentMatch{
        basic_doc_cm
        | states: %{
            0 => %{
              valid_end: true,
              edges: [{"text", 0}],
              wrap_cache: %{"x" => ["text" | :bad]}
            }
          }
      }

      assert {:error, _} =
               Schema.validate(%Schema{
                 basic
                 | nodes:
                     Map.put(basic.nodes, "doc", %NodeType{
                       basic_doc_nt
                       | content_match: bad_wc_cm
                     })
               })
    end

    test "rejects malformed packed attrs/marks/excludes, text attrs, and invalid schema_meta/node_types when is_map(node_types)" do
      min_s = Schema.new(%{"nodes" => [{"doc", %{"content" => "text*"}}, {"text", %{}}]})
      base_nodes = [{"doc", %{"content" => "text*"}}, {"text", %{}}]

      %ContentMatch{} = base_doc_cm = min_s.nodes["doc"].content_match
      %NodeType{} = base_top_nt = min_s.top_node_type

      put_packed = fn payload ->
        bin = :erlang.term_to_binary(payload)
        bad_cm = %ContentMatch{base_doc_cm | schema_meta: {:packed, bin}}
        bad_top = %NodeType{base_top_nt | content_match: bad_cm}

        %Schema{
          min_s
          | nodes: Map.put(min_s.nodes, "doc", bad_top),
            top_node_type: bad_top
        }
      end

      put_doc_cm = fn cm ->
        bad_top = %NodeType{base_top_nt | content_match: cm}

        %Schema{
          min_s
          | nodes: Map.put(min_s.nodes, "doc", bad_top),
            top_node_type: bad_top
        }
      end

      # Packed node/mark invalid attrs, marks, excludes, and text with attrs
      invalid_packed_payloads = [
        # node_spec invalid attrs
        {{{0, [{0, true, [{1, 0}]}]}}, [0, nil],
         %{"nodes" => [{"doc", %{"content" => "text*", "attrs" => :bad}}, {"text", %{}}]}},
        {{{0, [{0, true, [{1, 0}]}]}}, [0, nil],
         %{
           "nodes" => [{"doc", %{"content" => "text*", "attrs" => %{"a" => :bad}}}, {"text", %{}}]
         }},
        {{{0, [{0, true, [{1, 0}]}]}}, [0, nil],
         %{
           "nodes" => [
             {"doc", %{"content" => "text*", "attrs" => %{"a" => %{"validate" => 123}}}},
             {"text", %{}}
           ]
         }},
        {{{0, [{0, true, [{1, 0}]}]}}, [0, nil],
         %{
           "nodes" => [
             {"doc",
              %{"content" => "text*", "attrs" => %{"a" => %{"validate" => fn a, b -> a + b end}}}},
             {"text", %{}}
           ]
         }},
        # text node with attributes
        {{{0, [{0, true, [{1, 0}]}]}}, [0, nil],
         %{
           "nodes" => [
             {"doc", %{"content" => "text*"}},
             {"text", %{"attrs" => %{"a" => %{"default" => 1}}}}
           ]
         }},
        # node_spec invalid marks
        {{{0, [{0, true, [{1, 0}]}]}}, [0, nil],
         %{"nodes" => [{"doc", %{"content" => "text*", "marks" => "ghost"}}, {"text", %{}}]}},
        {{{0, [{0, true, [{1, 0}]}]}}, [0, nil],
         %{"nodes" => [{"doc", %{"content" => "text*", "marks" => 123}}, {"text", %{}}]}},
        # mark_spec invalid attrs and excludes
        {{{0, [{0, true, [{1, 0}]}]}}, [0, nil],
         %{"nodes" => base_nodes, "marks" => [{"em", %{"attrs" => :bad}}]}},
        {{{0, [{0, true, [{1, 0}]}]}}, [0, nil],
         %{"nodes" => base_nodes, "marks" => [{"em", %{"attrs" => %{"a" => :bad}}}]}},
        {{{0, [{0, true, [{1, 0}]}]}}, [0, nil],
         %{"nodes" => base_nodes, "marks" => [{"em", %{"excludes" => "ghost"}}]}},
        {{{0, [{0, true, [{1, 0}]}]}}, [0, nil],
         %{"nodes" => base_nodes, "marks" => [{"em", %{"excludes" => 123}}]}}
      ]

      for payload <- invalid_packed_payloads do
        assert {:error, _} = Schema.validate(put_packed.(payload))
      end

      # Valid node_types map paired with corrupt {:packed, bin} or invalid schema_meta
      valid_nt_map = %{"doc" => min_s.nodes["doc"], "text" => min_s.nodes["text"]}

      invalid_cms = [
        %ContentMatch{
          base_doc_cm
          | states: %{0 => %{valid_end: true, edges: []}},
            node_types: %{"text" => min_s.nodes["text"]},
            schema_meta: {:packed, <<1, 2, 3>>}
        },
        %ContentMatch{
          base_doc_cm
          | states: %{0 => %{valid_end: true, edges: [{"text", 0}]}},
            node_types: %{"text" => min_s.nodes["text"]},
            schema_meta: {:packed, <<1, 2, 3>>}
        },
        %ContentMatch{
          base_doc_cm
          | states: %{0 => %{valid_end: true, edges: [{"text", 0}]}},
            node_types: %{"text" => min_s.nodes["text"]},
            schema_meta: %{}
        },
        %ContentMatch{
          base_doc_cm
          | states: %{0 => %{valid_end: true, edges: [{"text", 0}]}},
            node_types: %{"text" => min_s.nodes["text"]},
            schema_meta: {:packed, 123}
        },
        %ContentMatch{
          base_doc_cm
          | states: %{0 => %{valid_end: true, edges: [{"text", 0}]}},
            node_types: %{"text" => min_s.nodes["text"]},
            schema_meta: %NodeType{name: "bad"}
        },
        %ContentMatch{
          base_doc_cm
          | states: %{0 => %{valid_end: true, edges: [{"text", 0}]}},
            node_types: valid_nt_map,
            schema_meta: %{marks: %{"em" => :bad}, top_node_name: "doc", lbr_name: nil}
        },
        %ContentMatch{
          base_doc_cm
          | states: %{0 => %{valid_end: true, edges: [{"text", 0}]}},
            node_types: valid_nt_map,
            schema_meta: %{marks: %{}, top_node_name: "missing_top", lbr_name: nil}
        },
        %ContentMatch{
          base_doc_cm
          | states: %{0 => %{valid_end: true, edges: [{"text", 0}]}},
            node_types: valid_nt_map,
            schema_meta: %{marks: %{}, top_node_name: "doc", lbr_name: "missing_lbr"}
        },
        %ContentMatch{
          base_doc_cm
          | states: %{0 => %{valid_end: true, edges: []}},
            node_types: %{"text" => :bad},
            schema_meta: nil
        },
        %ContentMatch{
          states: nil,
          next: [],
          node_types: nil,
          schema_meta: {:packed, <<1, 2, 3>>}
        }
      ]

      for cm <- invalid_cms do
        assert {:error, _} = Schema.validate(put_doc_cm.(cm))
      end

      # Valid node_types + schema_meta map (as produced by ContentMatch.with_schema/2) still passes
      valid_with_meta = %ContentMatch{
        base_doc_cm
        | states: %{0 => %{valid_end: true, edges: [{"text", 0}]}},
          node_types: valid_nt_map,
          schema_meta: %{marks: %{}, top_node_name: "doc", lbr_name: nil}
      }

      assert {:ok, _} = Schema.validate(put_doc_cm.(valid_with_meta))
    end

    test "rejects incomplete NodeType/MarkType structs, top_node_type text, corrupt wrap_cache, recursive node_types/next errors, and packed bundles missing text" do
      min_s = Schema.new(%{"nodes" => [{"doc", %{"content" => "text*"}}, {"text", %{}}]})
      %ContentMatch{} = base_cm = min_s.nodes["doc"].content_match
      %NodeType{} = base_top_nt = min_s.top_node_type

      put_cm = fn cm ->
        bad_top = %NodeType{base_top_nt | content_match: cm}

        %Schema{
          min_s
          | nodes: Map.put(min_s.nodes, "doc", bad_top),
            top_node_type: bad_top
        }
      end

      # 1. Incomplete NodeType / MarkType / text top_node_type / bad linebreak_replacement
      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | nodes:
                     Map.put(min_s.nodes, "p", %NodeType{
                       name: "p",
                       content_match: ContentMatch.empty()
                     })
               })

      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | nodes:
                     Map.put(min_s.nodes, "doc", %NodeType{
                       base_top_nt
                       | name: "mismatch"
                     })
               })

      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | nodes:
                     Map.put(min_s.nodes, "doc", %NodeType{
                       base_top_nt
                       | attrs: %{"a" => :bad}
                     })
               })

      assert {:error, _} = Schema.validate(%Schema{min_s | top_node_type: min_s.nodes["text"]})

      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | top_node_type: %NodeType{name: "doc", content_match: base_cm}
               })

      assert {:error, _} =
               Schema.validate(%Schema{min_s | marks: %{"em" => %MarkType{name: "em"}}})

      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | marks: %{
                     "em" => %MarkType{name: "em", rank: 0, attrs: %{}, excluded: [:bad]}
                   }
               })

      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | linebreak_replacement: %NodeType{base_top_nt | name: "doc"}
               })

      # 2. Top-level cm.wrap_cache ghost wrapper / non-map / states: nil binary wrapper
      assert {:error, _} =
               Schema.validate(
                 put_cm.(%ContentMatch{base_cm | wrap_cache: %{"text" => ["ghost"]}})
               )

      assert {:error, _} =
               Schema.validate(put_cm.(%ContentMatch{base_cm | wrap_cache: :bad_wc}))

      assert {:error, _} =
               Schema.validate(
                 put_cm.(%ContentMatch{
                   valid_end: true,
                   states: nil,
                   next: [],
                   wrap_cache: %{"text" => ["ghost"]}
                 })
               )

      # 3. Mixed-type or blank-NodeType state.wrap_cache
      assert {:error, _} =
               Schema.validate(
                 put_cm.(%ContentMatch{
                   base_cm
                   | states: %{
                       0 => %{
                         valid_end: true,
                         edges: [{"text", 0}],
                         wrap_cache: %{"text" => ["text", min_s.nodes["text"]]}
                       }
                     }
                 })
               )

      assert {:error, _} =
               Schema.validate(
                 put_cm.(%ContentMatch{
                   base_cm
                   | states: %{
                       0 => %{
                         valid_end: true,
                         edges: [{"text", 0}],
                         wrap_cache: %{"text" => [min_s.nodes["text"], "text"]}
                       }
                     }
                 })
               )

      assert {:error, _} =
               Schema.validate(
                 put_cm.(%ContentMatch{
                   base_cm
                   | states: %{
                       0 => %{
                         valid_end: true,
                         edges: [{"text", 0}],
                         wrap_cache: %{"text" => [%NodeType{name: "p"}]}
                       }
                     }
                 })
               )

      # 4. Blank NodeType or corrupt content_match inside node_types map (with nil or valid {:packed, bin} meta)
      assert {:error, _} =
               Schema.validate(
                 put_cm.(%ContentMatch{
                   base_cm
                   | states: %{0 => %{valid_end: true, edges: [{"p", 0}]}},
                     node_types: %{"p" => %NodeType{name: "p"}},
                     schema_meta: nil
                 })
               )

      assert {:error, _} =
               Schema.validate(
                 put_cm.(%ContentMatch{
                   base_cm
                   | states: %{0 => %{valid_end: true, edges: [{"p", 0}]}},
                     node_types: %{
                       "p" => %NodeType{
                         base_top_nt
                         | name: "p",
                           content_match: %ContentMatch{states: %{0 => :corrupt}, state_id: 0}
                       }
                     },
                     schema_meta: nil
                 })
               )

      assert {:error, _} =
               Schema.validate(
                 put_cm.(%ContentMatch{
                   base_cm
                   | states: %{0 => %{valid_end: true, edges: [{"p", 0}]}},
                     node_types: %{"p" => %NodeType{name: "p"}},
                     schema_meta: base_cm.schema_meta
                 })
               )

      # 5. states: nil with blank NodeType or corrupt next_cm in next
      p_nt = %NodeType{
        base_top_nt
        | name: "p",
          is_text: false,
          has_required_attrs: false,
          attrs: %{},
          default_attrs: %{}
      }

      assert {:error, _} =
               Schema.validate(
                 put_cm.(%ContentMatch{
                   valid_end: false,
                   states: nil,
                   next: [{%NodeType{name: "p"}, ContentMatch.empty()}],
                   wrap_cache: %{}
                 })
               )

      assert {:error, _} =
               Schema.validate(
                 put_cm.(%ContentMatch{
                   valid_end: false,
                   states: nil,
                   next: [
                     {p_nt,
                      %ContentMatch{valid_end: false, states: %{0 => :corrupt}, state_id: 0}}
                   ],
                   wrap_cache: %{}
                 })
               )

      # 6. Packed bundle missing "text" or invalid linebreakReplacement specs
      bin_no_text =
        :erlang.term_to_binary({
          {{0, [{0, true, [{0, 0}]}]}},
          [0],
          %{"nodes" => [{"doc", %{"content" => "doc*"}}]}
        })

      assert {:error, _} =
               Schema.validate(
                 put_cm.(%ContentMatch{
                   states: %{0 => %{valid_end: true, edges: [{"doc", 0}]}},
                   state_id: 0,
                   node_types: nil,
                   schema_meta: {:packed, bin_no_text}
                 })
               )

      bin_text_lbr =
        :erlang.term_to_binary({
          {{0, [{0, true, [{1, 0}]}]}},
          [0, nil],
          %{
            "nodes" => [
              {"doc", %{"content" => "text*"}},
              {"text", %{"linebreakReplacement" => true}}
            ]
          }
        })

      bin_non_inline_lbr =
        :erlang.term_to_binary({
          {{0, [{0, true, [{1, 0}]}]}},
          [0, nil, nil],
          %{
            "nodes" => [
              {"doc", %{"content" => "text*"}},
              {"text", %{}},
              {"hr", %{"linebreakReplacement" => true}}
            ]
          }
        })

      bin_two_lbrs =
        :erlang.term_to_binary({
          {{0, [{0, true, [{1, 0}]}]}},
          [0, nil, nil, nil],
          %{
            "nodes" => [
              {"doc", %{"content" => "text*"}},
              {"text", %{}},
              {"br1", %{"inline" => true, "linebreakReplacement" => true}},
              {"br2", %{"inline" => true, "linebreakReplacement" => true}}
            ]
          }
        })

      for bad_bin <- [bin_text_lbr, bin_non_inline_lbr, bin_two_lbrs] do
        assert {:error, _} =
                 Schema.validate(
                   put_cm.(%ContentMatch{
                     states: %{0 => %{valid_end: true, edges: [{"text", 0}]}},
                     state_id: 0,
                     node_types: nil,
                     schema_meta: {:packed, bad_bin}
                   })
                 )
      end

      # 7. Positive checks: Basic + List, update_node_types/2, precompute_wrappings/1, linebreakReplacement
      list_schema =
        Schema.new(%{
          "nodes" => Basic.nodes() |> List.add_list_nodes("paragraph block*", "block"),
          "marks" => Basic.marks()
        })

      assert {:ok, ^list_schema} = Schema.validate(list_schema)

      updated_cm =
        list_schema.nodes["doc"].content_match
        |> ContentMatch.precompute_wrappings()
        |> ContentMatch.update_node_types(list_schema.nodes)

      %NodeType{} = list_top = list_schema.top_node_type
      updated_top = %NodeType{list_top | content_match: updated_cm}

      assert {:ok, _} =
               Schema.validate(%Schema{
                 list_schema
                 | nodes: Map.put(list_schema.nodes, "doc", updated_top),
                   top_node_type: updated_top
               })

      lbr_nodes =
        Enum.map(Basic.nodes(), fn
          {"hard_break", spec} -> {"hard_break", Map.put(spec, "linebreakReplacement", true)}
          other -> other
        end)

      lbr_schema = Schema.new(%{"nodes" => lbr_nodes, "marks" => Basic.marks()})
      assert {:ok, ^lbr_schema} = Schema.validate(lbr_schema)
    end

    test "rejects compiled attrs missing :default or invalid :validate, inconsistent default_attrs, bad MarkType.instance/excluded, and bad NodeType mark_set/groups/spec/inline_content/schema" do
      min_s = Schema.new(%{"nodes" => [{"doc", %{"content" => "text*"}}, {"text", %{}}]})
      %NodeType{} = doc_nt = min_s.nodes["doc"]

      # 1. NodeType & MarkType attrs missing :default when has_default: true
      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | nodes:
                     Map.put(min_s.nodes, "p", %NodeType{
                       doc_nt
                       | name: "p",
                         attrs: %{"a" => %{has_default: true}},
                         has_required_attrs: false,
                         default_attrs: %{}
                     })
               })

      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | marks: %{
                     "em" => %MarkType{
                       name: "em",
                       rank: 0,
                       attrs: %{"a" => %{has_default: true}},
                       excluded: [],
                       excluded_names: MapSet.new(),
                       instance: nil
                     }
                   }
               })

      # Invalid :validate on compiled attrs and inconsistent default_attrs
      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | nodes:
                     Map.put(min_s.nodes, "p", %NodeType{
                       doc_nt
                       | name: "p",
                         attrs: %{"a" => %{has_default: true, default: 1, validate: :bad}},
                         has_required_attrs: false,
                         default_attrs: %{"a" => 1}
                     })
               })

      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | nodes:
                     Map.put(min_s.nodes, "p", %NodeType{
                       doc_nt
                       | name: "p",
                         attrs: %{"a" => %{has_default: true, default: 1}},
                         has_required_attrs: false,
                         default_attrs: %{}
                     })
               })

      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | nodes:
                     Map.put(min_s.nodes, "p", %NodeType{
                       doc_nt
                       | name: "p",
                         attrs: %{"a" => %{has_default: false}},
                         has_required_attrs: true,
                         default_attrs: %{}
                     })
               })

      # 2. MarkType.instance with invalid inner MarkType, wrong inner name, or invalid excluded/spec
      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | marks: %{
                     "em" => %MarkType{
                       name: "em",
                       rank: 0,
                       attrs: %{},
                       excluded: [],
                       excluded_names: MapSet.new(),
                       instance: %Mark{
                         type: %MarkType{name: "em", excluded: :bad, excluded_names: nil},
                         attrs: %{}
                       }
                     }
                   }
               })

      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | marks: %{
                     "em" => %MarkType{
                       name: "em",
                       rank: 0,
                       attrs: %{},
                       excluded: [],
                       excluded_names: MapSet.new(),
                       instance: %Mark{
                         type: %MarkType{
                           name: "wrong",
                           rank: 0,
                           attrs: %{},
                           excluded: [],
                           excluded_names: MapSet.new(),
                           instance: nil
                         },
                         attrs: %{}
                       }
                     }
                   }
               })

      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | marks: %{
                     "em" => %MarkType{
                       name: "em",
                       rank: 0,
                       attrs: %{},
                       excluded: [%MarkType{name: "em", rank: :bad}],
                       excluded_names: MapSet.new(),
                       instance: nil
                     }
                   }
               })

      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | marks: %{
                     "em" => %MarkType{
                       name: "em",
                       rank: 0,
                       spec: :bad,
                       attrs: %{},
                       excluded: [],
                       excluded_names: MapSet.new(),
                       instance: nil
                     }
                   }
               })

      # 3. NodeType with bad mark_set, mark_set_names, groups, spec, inline_content, schema
      for bad_doc_nt <- [
            %NodeType{doc_nt | mark_set: [:bad], mark_set_names: nil},
            %NodeType{doc_nt | mark_set_names: MapSet.new([:bad])},
            %NodeType{doc_nt | groups: :bad},
            %NodeType{doc_nt | groups: [:bad]},
            %NodeType{doc_nt | groups: ["block" | :bad]},
            %NodeType{doc_nt | spec: nil},
            %NodeType{doc_nt | inline_content: :bad},
            %NodeType{doc_nt | schema: :bad}
          ] do
        assert {:error, _} =
                 Schema.validate(%Schema{
                   min_s
                   | nodes: Map.put(min_s.nodes, "doc", bad_doc_nt),
                     top_node_type: bad_doc_nt
                 })
      end
    end

    test "rejects malformed subschemas on nt.schema/mt.schema/elem.schema, mismatched mt.instance attrs, and invalid spec attr validate rules" do
      min_s = Schema.new(%{"nodes" => [{"doc", %{"content" => "text*"}}, {"text", %{}}]})
      %NodeType{} = doc_nt = min_s.nodes["doc"]
      %NodeType{} = text_nt = min_s.nodes["text"]
      standalone_cm = ContentMatch.parse("text*", %{"text" => text_nt}, ["text"])

      # 1. Malformed nt.schema (linebreak_replacement / top_node_type / nodes / marks)
      for bad_subschema <- [
            %Schema{linebreak_replacement: :bad},
            %Schema{nodes: %{}, marks: %{}, linebreak_replacement: :bad},
            %Schema{nodes: %{}, marks: %{}, top_node_type: :bad},
            %Schema{
              nodes: %{"doc" => doc_nt, "text" => text_nt},
              marks: %{},
              top_node_type: %NodeType{name: "missing"}
            },
            %Schema{
              nodes: %{"doc" => doc_nt, "text" => text_nt},
              marks: %{},
              linebreak_replacement: %NodeType{
                name: "missing",
                is_inline: true,
                is_leaf: true,
                is_text: false
              }
            },
            %Schema{nodes: %{"doc" => %NodeType{name: "other"}}, marks: %{}},
            %Schema{nodes: %{}, marks: %{"em" => %MarkType{name: "other"}}}
          ] do
        bad_doc_nt = %NodeType{doc_nt | schema: bad_subschema, content_match: standalone_cm}

        assert {:error, _} =
                 Schema.validate(%Schema{
                   min_s
                   | nodes: %{"doc" => bad_doc_nt, "text" => text_nt},
                     top_node_type: bad_doc_nt
                 })
      end

      # 2. Malformed mt.schema and elem.schema in excluded
      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | marks: %{
                     "em" => %MarkType{
                       name: "em",
                       rank: 0,
                       schema: %Schema{top_node_type: :bad},
                       attrs: %{},
                       excluded: [],
                       excluded_names: MapSet.new(),
                       instance: nil
                     }
                   }
               })

      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | marks: %{
                     "em" => %MarkType{
                       name: "em",
                       rank: 0,
                       attrs: %{},
                       excluded: [
                         %MarkType{
                           name: "em",
                           rank: 0,
                           schema: %Schema{nodes: %{}, marks: %{}, top_node_type: :bad},
                           attrs: %{},
                           excluded: [],
                           excluded_names: MapSet.new(),
                           instance: nil
                         }
                       ],
                       excluded_names: MapSet.new(["em"]),
                       instance: nil
                     }
                   }
               })

      # 3. Mismatched mt.instance.type.attrs and extra keys in mt.instance.attrs
      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | marks: %{
                     "em" => %MarkType{
                       name: "em",
                       rank: 0,
                       attrs: %{"a" => %{has_default: true, default: 1}},
                       excluded: [],
                       excluded_names: MapSet.new(),
                       instance: %Mark{
                         type: %MarkType{
                           name: "em",
                           rank: 0,
                           attrs: %{},
                           excluded: [],
                           excluded_names: MapSet.new(),
                           instance: nil
                         },
                         attrs: %{"a" => 1}
                       }
                     }
                   }
               })

      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | marks: %{
                     "em" => %MarkType{
                       name: "em",
                       rank: 0,
                       attrs: %{},
                       excluded: [],
                       excluded_names: MapSet.new(),
                       instance: %Mark{
                         type: %MarkType{
                           name: "em",
                           rank: 0,
                           attrs: %{},
                           excluded: [],
                           excluded_names: MapSet.new(),
                           instance: nil
                         },
                         attrs: %{"evil" => 1}
                       }
                     }
                   }
               })

      # 4. Schema.validate(spec) rejects invalid "validate" attr specs & round-trips validly
      assert {:error, _} =
               Schema.validate(%{
                 "nodes" => [
                   {"doc",
                    %{
                      "content" => "text*",
                      "attrs" => %{"a" => %{"default" => 1, "validate" => :bad}}
                    }},
                   {"text", %{}}
                 ]
               })

      assert {:error, _} =
               Schema.validate(%{
                 "nodes" => [
                   {"doc",
                    %{
                      "content" => "text*",
                      "attrs" => %{"a" => %{"default" => 1, "validate" => fn _, _ -> :ok end}}
                    }},
                   {"text", %{}}
                 ]
               })

      assert {:error, _} =
               Schema.validate(%{
                 "nodes" => [{"doc", %{"content" => "text*"}}, {"text", %{}}],
                 "marks" => [
                   {"em", %{"attrs" => %{"a" => %{"default" => 1, "validate" => :bad}}}}
                 ]
               })

      # Valid spec with custom 1-arity validate closure passes Schema.validate(spec) AND Schema.validate(compiled)
      assert {:ok, compiled} =
               Schema.validate(%{
                 "nodes" => [
                   {"doc",
                    %{
                      "content" => "text*",
                      "attrs" => %{
                        "a" => %{
                          "default" => 1,
                          "validate" => fn v -> if !is_integer(v), do: raise("bad") end
                        }
                      }
                    }},
                   {"text", %{}}
                 ]
               })

      assert {:ok, ^compiled} = Schema.validate(compiled)

      # Hydrated schema with linebreakReplacement passes Schema.validate/1
      lbr_nodes =
        Enum.map(Basic.nodes(), fn
          {"hard_break", spec} -> {"hard_break", Map.put(spec, "linebreakReplacement", true)}
          other -> other
        end)

      lbr_schema = Schema.new(%{"nodes" => lbr_nodes, "marks" => Basic.marks()})
      hydrated_doc = NodeType.create_and_fill(lbr_schema.nodes["doc"])
      assert %Node{} = hydrated_doc
      assert {:ok, _} = Schema.validate(hydrated_doc.type.schema)
      first_child = hd(hydrated_doc.content.content)
      assert Schema.valid_node_type_fields?(first_child.type.name, first_child.type)
      assert %Schema{top_node_type: nil} = first_child.type.schema
      assert first_child.type.schema.linebreak_replacement.name == "hard_break"
    end

    test "rejects poisoned top_node_type.schema.nodes entries and uncovered edges in subschemas" do
      basic = Basic.schema()
      top_schema = basic.top_node_type.schema

      # 1. Poisoned attrs in top_node_type.schema.nodes["paragraph"]
      poisoned_p = %NodeType{name: "paragraph", attrs: :poison}

      poisoned_subschema = %{
        top_schema
        | nodes: Map.put(top_schema.nodes, "paragraph", poisoned_p),
          linebreak_replacement: nil
      }

      poisoned_top = %{basic.top_node_type | schema: poisoned_subschema}

      forged_poisoned = %{
        basic
        | top_node_type: poisoned_top,
          nodes: Map.put(basic.nodes, "doc", poisoned_top)
      }

      assert {:error, _} = Schema.validate(forged_poisoned)

      # 2. Subschema with non-nil top_node_type missing an edge target from doc's content_match
      incomplete_subschema = %{
        top_schema
        | nodes: Map.delete(top_schema.nodes, "paragraph"),
          linebreak_replacement: nil
      }

      incomplete_top = %{basic.top_node_type | schema: incomplete_subschema}

      forged_incomplete = %{
        basic
        | top_node_type: incomplete_top,
          nodes: Map.put(basic.nodes, "doc", incomplete_top)
      }

      assert {:error, _} = Schema.validate(forged_incomplete)

      # 3. Subschema node with nil content_match
      nil_cm_p = %{top_schema.nodes["paragraph"] | content_match: nil}

      nil_cm_subschema = %{
        top_schema
        | nodes: Map.put(top_schema.nodes, "paragraph", nil_cm_p)
      }

      nil_cm_top = %{basic.top_node_type | schema: nil_cm_subschema}

      forged_nil_cm = %{
        basic
        | top_node_type: nil_cm_top,
          nodes: Map.put(basic.nodes, "doc", nil_cm_top)
      }

      assert {:error, _} = Schema.validate(forged_nil_cm)

      # 4. Subschema node with unresolvable DFA
      unresolvable_bq = %{
        top_schema.nodes["blockquote"]
        | content_match: %{
            top_schema.nodes["blockquote"].content_match
            | node_types: nil,
              schema_meta: nil
          }
      }

      unresolvable_subschema = %{
        top_schema
        | nodes: Map.put(top_schema.nodes, "blockquote", unresolvable_bq)
      }

      unresolvable_top = %{basic.top_node_type | schema: unresolvable_subschema}

      forged_unresolvable = %{
        basic
        | top_node_type: unresolvable_top,
          nodes: Map.put(basic.nodes, "doc", unresolvable_top)
      }

      assert {:error, _} = Schema.validate(forged_unresolvable)
    end

    test "rejects extra keys in NodeType.default_attrs and malformed subschema linebreak_replacement or text node" do
      min_s = Schema.new(%{"nodes" => [{"doc", %{"content" => "text*"}}, {"text", %{}}]})
      %Schema{} = basic_s = Basic.schema()
      %NodeType{} = min_doc = min_s.nodes["doc"]
      %NodeType{} = min_text = min_s.nodes["text"]
      %NodeType{} = basic_heading = basic_s.nodes["heading"]
      %NodeType{} = basic_code = basic_s.nodes["code_block"]
      %NodeType{} = basic_p = basic_s.nodes["paragraph"]

      # 1. Extra keys in default_attrs on doc and text
      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | nodes:
                     Map.put(min_s.nodes, "doc", %NodeType{
                       min_doc
                       | default_attrs: %{"evil" => 1}
                     })
               })

      assert {:error, _} =
               Schema.validate(%Schema{
                 min_s
                 | nodes:
                     Map.put(min_s.nodes, "text", %NodeType{
                       min_text
                       | default_attrs: %{"evil" => 1}
                     })
               })

      assert {:error, _} =
               Schema.validate(%Schema{
                 basic_s
                 | nodes:
                     Map.put(basic_s.nodes, "heading", %NodeType{
                       basic_heading
                       | default_attrs: %{"level" => 1, "evil" => 2}
                     })
               })

      # 2. Malformed s.linebreak_replacement in nt.schema (nil attrs, required attrs, bad schema)
      tampered_sub_nil_attrs = %Schema{
        spec: %{},
        nodes: %{"text" => basic_s.nodes["text"]},
        marks: %{},
        top_node_type: nil,
        linebreak_replacement: %NodeType{
          name: "hard_break",
          is_inline: true,
          is_leaf: true,
          is_text: false,
          attrs: nil,
          default_attrs: nil,
          has_required_attrs: false
        }
      }

      assert {:error, _} =
               Schema.validate(%Schema{
                 basic_s
                 | nodes:
                     Map.put(basic_s.nodes, "code_block", %NodeType{
                       basic_code
                       | schema: tampered_sub_nil_attrs
                     })
               })

      tampered_sub_req_lbr = %Schema{
        spec: %{},
        nodes: %{"text" => basic_s.nodes["text"]},
        marks: %{},
        top_node_type: nil,
        linebreak_replacement: %NodeType{
          name: "hard_break",
          is_inline: true,
          is_leaf: true,
          is_text: false,
          attrs: %{"x" => %{has_default: false}},
          default_attrs: nil,
          has_required_attrs: true
        }
      }

      assert {:error, _} =
               Schema.validate(%Schema{
                 basic_s
                 | nodes:
                     Map.put(basic_s.nodes, "code_block", %NodeType{
                       basic_code
                       | schema: tampered_sub_req_lbr
                     })
               })

      # 3. Malformed s.nodes["text"] in nt.schema
      tampered_sub_text = %Schema{
        spec: %{},
        nodes: %{"text" => %NodeType{name: "text", default_attrs: %{"evil" => 1}}},
        marks: %{},
        top_node_type: nil,
        linebreak_replacement: %NodeType{
          name: "hard_break",
          is_inline: true,
          is_leaf: true,
          is_text: false,
          attrs: %{},
          default_attrs: %{},
          has_required_attrs: false
        }
      }

      assert {:error, _} =
               Schema.validate(%Schema{
                 basic_s
                 | nodes:
                     Map.put(basic_s.nodes, "paragraph", %NodeType{
                       basic_p
                       | schema: tampered_sub_text
                     })
               })
    end

    test "rejects subschema lbr/text invalid content_match, flags, corrupted lbr.schema/text.schema, and top-level lbr required attrs" do
      %Schema{} = basic_s = Basic.schema()
      %NodeType{} = basic_code = basic_s.nodes["code_block"]
      %NodeType{} = basic_p = basic_s.nodes["paragraph"]
      %NodeType{} = basic_text = basic_s.nodes["text"]
      %NodeType{} = basic_hb = basic_s.nodes["hard_break"]

      valid_lbr = %NodeType{
        name: "hard_break",
        spec: %{},
        groups: [],
        is_inline: true,
        is_leaf: true,
        is_block: false,
        is_text: false,
        attrs: %{},
        default_attrs: %{},
        has_required_attrs: false,
        content_match: ContentMatch.empty()
      }

      %ContentMatch{} = bq_cm = basic_s.nodes["blockquote"].content_match

      unresolvable_cm = %ContentMatch{
        bq_cm
        | node_types: nil,
          schema_meta: nil
      }

      # 1. nt.schema.linebreak_replacement with content_match: nil, valid_end: false, or unresolvable content_match
      for bad_cm <- [nil, %ContentMatch{valid_end: false, states: nil, next: []}, unresolvable_cm] do
        sub_bad_lbr_cm = %Schema{
          spec: %{},
          nodes: %{"text" => basic_text},
          marks: %{},
          top_node_type: nil,
          linebreak_replacement: %NodeType{valid_lbr | content_match: bad_cm}
        }

        assert {:error, _} =
                 Schema.validate(%Schema{
                   basic_s
                   | nodes:
                       Map.put(basic_s.nodes, "code_block", %NodeType{
                         basic_code
                         | schema: sub_bad_lbr_cm
                       })
                 })
      end

      # 2. nt.schema.linebreak_replacement.schema corrupted
      poison_lbr_schemas = [
        %Schema{
          spec: %{},
          nodes: %{"text" => nil},
          marks: %{},
          top_node_type: nil,
          linebreak_replacement: valid_lbr
        },
        %Schema{
          spec: %{},
          nodes: %{"text" => %NodeType{basic_text | content_match: nil, schema: nil}},
          marks: %{},
          top_node_type: nil,
          linebreak_replacement: valid_lbr
        },
        %Schema{
          spec: %{},
          nodes: %{"text" => basic_text},
          marks: :bad,
          top_node_type: nil,
          linebreak_replacement: valid_lbr
        }
      ]

      for poison <- poison_lbr_schemas do
        sub_poison_lbr_s = %Schema{
          spec: %{},
          nodes: %{"text" => basic_text},
          marks: %{},
          top_node_type: nil,
          linebreak_replacement: %NodeType{valid_lbr | schema: poison}
        }

        assert {:error, _} =
                 Schema.validate(%Schema{
                   basic_s
                   | nodes:
                       Map.put(basic_s.nodes, "code_block", %NodeType{
                         basic_code
                         | schema: sub_poison_lbr_s
                       })
                 })
      end

      # Overly deep subschema chain (> 8 levels) is rejected cleanly
      deep_sub =
        Enum.reduce(1..10, nil, fn _idx, acc ->
          %Schema{
            spec: %{},
            nodes: %{"text" => %NodeType{basic_text | schema: nil}},
            marks: %{},
            top_node_type: nil,
            linebreak_replacement: %NodeType{valid_lbr | schema: acc}
          }
        end)

      assert {:error, _} =
               Schema.validate(%Schema{
                 basic_s
                 | nodes:
                     Map.put(basic_s.nodes, "code_block", %NodeType{basic_code | schema: deep_sub})
               })

      # 3. Top-level schema.linebreak_replacement with has_required_attrs: true or invalid content_match
      req_hb = %NodeType{
        basic_hb
        | attrs: %{"x" => %{has_default: false, default: nil, validate: nil}},
          default_attrs: nil,
          has_required_attrs: true
      }

      assert {:error, _} =
               Schema.validate(%Schema{
                 basic_s
                 | nodes: Map.put(basic_s.nodes, "hard_break", req_hb),
                   linebreak_replacement: req_hb
               })

      assert {:error, _} =
               Schema.validate(%Schema{
                 basic_s
                 | linebreak_replacement: %NodeType{
                     basic_hb
                     | content_match: %ContentMatch{valid_end: false, states: nil, next: []}
                   }
               })

      # 4. nt.schema.nodes["text"] with content_match: nil, unresolvable, valid_end: false, invalid flags, or bad schema
      bad_sub_texts = [
        %NodeType{basic_text | content_match: nil, schema: nil},
        %NodeType{basic_text | content_match: unresolvable_cm, schema: nil},
        %NodeType{
          basic_text
          | content_match: %ContentMatch{valid_end: false, states: nil, next: []},
            schema: nil
        },
        %NodeType{basic_text | is_inline: false, schema: nil},
        %NodeType{basic_text | is_leaf: false, schema: nil},
        %NodeType{basic_text | is_block: true, schema: nil},
        %NodeType{
          basic_text
          | schema: %Schema{
              spec: %{},
              nodes: %{"text" => nil},
              marks: %{},
              top_node_type: nil,
              linebreak_replacement: nil
            }
        }
      ]

      for bad_text <- bad_sub_texts do
        sub_bad_text = %Schema{
          spec: %{},
          nodes: %{"text" => bad_text},
          marks: %{},
          top_node_type: nil,
          linebreak_replacement: valid_lbr
        }

        assert {:error, _} =
                 Schema.validate(%Schema{
                   basic_s
                   | nodes:
                       Map.put(basic_s.nodes, "paragraph", %NodeType{
                         basic_p
                         | schema: sub_bad_text
                       })
                 })
      end

      # 5. Top-level schema.nodes["text"] with invalid flags or valid_end: false
      for bad_top_text <- [
            %NodeType{basic_text | is_inline: false},
            %NodeType{basic_text | is_leaf: false},
            %NodeType{basic_text | is_block: true},
            %NodeType{
              basic_text
              | content_match: %ContentMatch{valid_end: false, states: nil, next: []}
            }
          ] do
        assert {:error, _} =
                 Schema.validate(%Schema{
                   basic_s
                   | nodes: Map.put(basic_s.nodes, "text", bad_top_text)
                 })
      end

      # 6. Valid subschema with valid lbr, valid lbr.schema, and valid text passes
      valid_sub = %Schema{
        spec: %{},
        nodes: %{"text" => basic_text},
        marks: %{},
        top_node_type: nil,
        linebreak_replacement: %NodeType{
          valid_lbr
          | schema: %Schema{
              spec: %{},
              nodes: %{"text" => %NodeType{basic_text | schema: nil}},
              marks: %{},
              top_node_type: nil,
              linebreak_replacement: valid_lbr
            }
        }
      }

      assert {:ok, _} =
               Schema.validate(%Schema{
                 basic_s
                 | nodes:
                     Map.put(basic_s.nodes, "code_block", %NodeType{
                       basic_code
                       | schema: valid_sub
                     })
               })
    end

    test "rejects NodeType.schema/lbr.schema missing text, bad lbr/text spec/is_block/groups/mark_set, bad subschema marks, and Mark.clear_incompatible falls back cleanly" do
      %Schema{} = basic_s = Basic.schema()
      %NodeType{} = basic_code = basic_s.nodes["code_block"]
      %NodeType{} = basic_p = basic_s.nodes["paragraph"]
      %NodeType{} = basic_text = basic_s.nodes["text"]
      %NodeType{} = basic_hb = basic_s.nodes["hard_break"]

      valid_lbr = %NodeType{
        basic_hb
        | schema: nil,
          content_match: ContentMatch.empty()
      }

      # 1. NodeType.schema missing "text" in nodes (empty or only lbr) is rejected
      sub_empty_nodes = %Schema{
        spec: %{},
        nodes: %{},
        marks: %{},
        top_node_type: nil,
        linebreak_replacement: nil
      }

      sub_only_lbr = %Schema{
        spec: %{},
        nodes: %{"hard_break" => valid_lbr},
        marks: %{},
        top_node_type: nil,
        linebreak_replacement: valid_lbr
      }

      for bad_sub <- [sub_empty_nodes, sub_only_lbr] do
        assert {:error, _} =
                 Schema.validate(%Schema{
                   basic_s
                   | nodes:
                       Map.put(basic_s.nodes, "paragraph", %NodeType{
                         basic_p
                         | schema: bad_sub
                       })
                 })
      end

      # lbr.schema missing "text" is also rejected
      sub_lbr_no_text = %Schema{
        spec: %{},
        nodes: %{"text" => %NodeType{basic_text | schema: nil}},
        marks: %{},
        top_node_type: nil,
        linebreak_replacement: %NodeType{valid_lbr | schema: sub_empty_nodes}
      }

      assert {:error, _} =
               Schema.validate(%Schema{
                 basic_s
                 | nodes:
                     Map.put(basic_s.nodes, "code_block", %NodeType{
                       basic_code
                       | schema: sub_lbr_no_text
                     })
               })

      # MarkType.schema with nodes: %{} continues to pass
      assert {:ok, _} = Schema.validate(basic_s)

      # 2. Subschema lbr with invalid spec, is_block, groups, mark_set, or mark_set_names is rejected
      bad_lbr_variants = [
        %NodeType{valid_lbr | spec: nil},
        %NodeType{valid_lbr | spec: :bad},
        %NodeType{valid_lbr | is_block: true},
        %NodeType{valid_lbr | is_block: nil},
        %NodeType{valid_lbr | groups: :bad},
        %NodeType{valid_lbr | groups: [:bad]},
        %NodeType{valid_lbr | groups: ["inline" | :bad]},
        %NodeType{valid_lbr | mark_set: [:bad]},
        %NodeType{valid_lbr | mark_set_names: MapSet.new([:bad])}
      ]

      for bad_lbr <- bad_lbr_variants do
        sub_bad_lbr = %Schema{
          spec: %{},
          nodes: %{"text" => %NodeType{basic_text | schema: nil}},
          marks: %{},
          top_node_type: nil,
          linebreak_replacement: bad_lbr
        }

        assert {:error, _} =
                 Schema.validate(%Schema{
                   basic_s
                   | nodes:
                       Map.put(basic_s.nodes, "code_block", %NodeType{
                         basic_code
                         | schema: sub_bad_lbr
                       })
                 })
      end

      # Top-level schema.linebreak_replacement with is_block: true is rejected
      assert {:error, _} =
               Schema.validate(%Schema{
                 basic_s
                 | linebreak_replacement: %NodeType{basic_hb | is_block: true}
               })

      # 3. Subschema text_nt with invalid spec, groups, mark_set, mark_set_names, or default_attrs is rejected
      bad_text_variants = [
        %NodeType{basic_text | schema: nil, spec: nil},
        %NodeType{basic_text | schema: nil, spec: :bad},
        %NodeType{basic_text | schema: nil, groups: :bad},
        %NodeType{basic_text | schema: nil, groups: [:bad]},
        %NodeType{basic_text | schema: nil, mark_set: [:bad]},
        %NodeType{basic_text | schema: nil, mark_set_names: MapSet.new([:bad])},
        %NodeType{basic_text | schema: nil, default_attrs: nil}
      ]

      for bad_text <- bad_text_variants do
        sub_bad_text = %Schema{
          spec: %{},
          nodes: %{"text" => bad_text},
          marks: %{},
          top_node_type: nil,
          linebreak_replacement: nil
        }

        assert {:error, _} =
                 Schema.validate(%Schema{
                   basic_s
                   | nodes:
                       Map.put(basic_s.nodes, "paragraph", %NodeType{
                         basic_p
                         | schema: sub_bad_text
                       })
                 })
      end

      # 4. Subschema marks with malformed MarkType struct is rejected
      sub_bad_marks = %Schema{
        spec: %{},
        nodes: %{"text" => %NodeType{basic_text | schema: nil}},
        marks: %{"em" => %MarkType{name: "em", rank: :bad}},
        top_node_type: nil,
        linebreak_replacement: nil
      }

      assert {:error, _} =
               Schema.validate(%Schema{
                 basic_s
                 | nodes:
                     Map.put(basic_s.nodes, "paragraph", %NodeType{
                       basic_p
                       | schema: sub_bad_marks
                     })
               })

      # 5. Defensive fallback in Mark.clear_incompatible/5 when programmatic parent_type.schema lacks "text"
      %Node{} =
        doc =
        Schema.node(basic_s, "doc", nil, [
          Schema.node(basic_s, "code_block", nil, [Schema.text(basic_s, "a\nb")])
        ])

      p_without_text_schema = %NodeType{basic_p | schema: sub_empty_nodes}

      tr =
        ProsemirrorEx.Transform.new(doc)
        |> ProsemirrorEx.Transform.Structure.set_block_type(1, 1, p_without_text_schema)

      assert :ok == Node.check(tr.doc)
      assert Node.text_content(tr.doc) == "a b"

      # When neither parent_type.schema nor doc.type.schema has "text", raises ArgumentError cleanly
      %NodeType{} = doc_type = doc.type

      doc_no_text_schema = %Node{
        doc
        | type: %NodeType{doc_type | schema: sub_empty_nodes}
      }

      assert_raise ArgumentError, ~r/missing 'text'/, fn ->
        ProsemirrorEx.Transform.Mark.clear_incompatible(
          ProsemirrorEx.Transform.new(doc_no_text_schema),
          0,
          p_without_text_schema
        )
      end
    end
  end

  describe "H2 max_depth decode guard & H5 valid UTF-8 enforcement" do
    defp nested_blockquotes_json(levels) do
      leaf = %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => "deep"}]}

      nested =
        Enum.reduce(1..levels, leaf, fn _, inner ->
          %{"type" => "blockquote", "content" => [inner]}
        end)

      %{"type" => "doc", "content" => [nested]}
    end

    test "Node.decode/3 and Node.from_json/3 enforce default max_depth (128) and custom max_depth" do
      schema = Basic.schema()

      # 500 nested blockquotes exceed default max_depth=128 cleanly
      deep_500 = nested_blockquotes_json(500)
      assert {:error, msg} = Node.decode(schema, deep_500)
      assert msg =~ "Maximum nesting depth (128) exceeded"

      assert_raise ArgumentError, ~r/Maximum nesting depth \(128\) exceeded/, fn ->
        Node.from_json(schema, deep_500)
      end

      # Custom max_depth boundary: doc(1) -> bq(2) -> bq(3) -> p(4) -> text(5) => depth 5
      depth_5_json = nested_blockquotes_json(2)
      assert {:ok, %Node{}} = Node.decode(schema, depth_5_json, max_depth: 5)
      assert {:error, msg4} = Node.decode(schema, depth_5_json, max_depth: 4)
      assert msg4 =~ "Maximum nesting depth (4) exceeded"

      # :infinity disables the depth guard
      assert {:ok, %Node{}} =
               Node.decode(schema, nested_blockquotes_json(140), max_depth: :infinity)

      # Invalid max_depth or unknown options return {:error, _} on decode and raise on from_json
      for bad_opts <- [[max_depth: 0], [max_depth: -1], [max_depth: "10"], [unknown: true]] do
        assert {:error, _} = Node.decode(schema, depth_5_json, bad_opts)

        assert_raise ArgumentError, fn ->
          Node.from_json(schema, depth_5_json, bad_opts)
        end
      end
    end

    test "Slice.from_json/3 and Slice.decode/3 enforce max_depth and validate options strictly" do
      schema = Basic.schema()

      leaf = %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => "x"}]}

      nested_500 =
        Enum.reduce(1..500, leaf, fn _, inner ->
          %{"type" => "blockquote", "content" => [inner]}
        end)

      deep_slice_json = %{"content" => [nested_500]}

      assert {:error, msg} = Slice.decode(schema, deep_slice_json)
      assert msg =~ "Maximum nesting depth (128) exceeded"

      assert_raise ArgumentError, ~r/Maximum nesting depth \(128\) exceeded/, fn ->
        Slice.from_json(schema, deep_slice_json)
      end

      # Small slice within custom max_depth passes; exceeding fails
      nested_2 = %{"content" => [%{"type" => "blockquote", "content" => [leaf]}]}
      assert {:ok, %Slice{}} = Slice.decode(schema, nested_2, max_depth: 3)
      assert {:error, _} = Slice.decode(schema, nested_2, max_depth: 2)

      # Unknown options rejected via Keyword.validate!(opts, [:insert, :max_depth])
      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Slice.from_json(schema, nested_2, bogus: true)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Slice.from_json(schema, nil, bogus: true)
      end

      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Slice.from_json(schema, %{}, bogus: true)
      end
    end

    test "rejects invalid UTF-8 binaries in Node.decode/2, Schema.text/3, and Slice.decode/2" do
      schema = Basic.schema()
      bad_utf8 = <<0xFF, 0xFE>>

      assert_raise ArgumentError, ~r/invalid UTF-8/, fn ->
        Schema.text(schema, bad_utf8)
      end

      bad_doc_json = %{
        "type" => "doc",
        "content" => [
          %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => bad_utf8}]}
        ]
      }

      assert {:error, msg} = Node.decode(schema, bad_doc_json)
      assert msg =~ "invalid UTF-8"

      assert_raise ArgumentError, ~r/invalid UTF-8/, fn ->
        Node.from_json(schema, bad_doc_json)
      end

      bad_slice_json = %{
        "content" => [%{"type" => "text", "text" => bad_utf8}]
      }

      assert {:error, slice_msg} = Slice.decode(schema, bad_slice_json)
      assert slice_msg =~ "invalid UTF-8"

      assert_raise ArgumentError, ~r/invalid UTF-8/, fn ->
        Slice.from_json(schema, bad_slice_json)
      end
    end
  end
end
