defmodule ProsemirrorEx.Model.ProtocolsTest do
  use ExUnit.Case, async: true

  alias ProsemirrorEx.Model.{Fragment, MarkType, Node, Schema, Slice}
  import ProsemirrorEx.TestHelpers

  describe "Inspect protocol" do
    test "Node inspect produces debug string" do
      {doc_node, _} = doc([p(["hello"])])
      result = inspect(doc_node)
      assert result =~ "doc"
      assert result =~ "paragraph"
      assert result =~ "hello"
    end

    test "text node inspect shows quoted text" do
      schema = test_schema()
      text_node = Schema.text(schema, "hello")
      result = inspect(text_node)
      assert result == "\"hello\""
    end

    test "marked text node inspect wraps with mark names" do
      {_, _} = doc([p([])])
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"])
      text_node = Schema.text(schema, "hello", [em_mark])
      result = inspect(text_node)
      assert result == "em(\"hello\")"
    end

    test "Fragment inspect shows children" do
      {doc_node, _} = doc([p(["hello"]), p(["world"])])
      result = inspect(doc_node.content)
      assert result =~ "paragraph"
    end

    test "empty Fragment inspect" do
      result = inspect(Fragment.empty())
      assert result == "<fragment>"
    end

    test "Mark inspect shows type name" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"])
      result = inspect(em_mark)
      assert result == "em"
    end

    test "Mark with attrs inspect shows attrs" do
      schema = test_schema()

      link_mark =
        MarkType.create(schema.marks["link"], %{"href" => "https://example.com", "title" => nil})

      result = inspect(link_mark)
      assert result =~ "link"
      assert result =~ "href"
      assert result =~ "https://example.com"
    end

    test "Slice inspect shows open depths" do
      {doc_node, _} = doc([p(["hello"]), p(["world"])])
      slice = Node.slice(doc_node, 0, 7)
      result = inspect(slice)
      assert result =~ "("
      assert result =~ ","
    end

    test "ResolvedPos and NodeRange inspect" do
      {doc_node, _} = doc([p(["hello"])])
      r1 = Node.resolve(doc_node, 2)
      r2 = Node.resolve(doc_node, 4)
      range = ProsemirrorEx.Model.ResolvedPos.block_range(r1, r2)

      assert inspect(r1) == "paragraph_0:1"
      assert inspect(range) =~ "<NodeRange"
    end

    test "Node inspect respects limit and printable_limit on large documents" do
      paragraphs = for i <- 1..50, do: p(["para-#{i}"])
      {large_doc, _} = doc(paragraphs)

      limited = inspect(large_doc, limit: 5)
      assert limited =~ "doc("
      assert limited =~ "para-1"
      assert limited =~ "..."
      refute limited =~ "para-50"
      refute limited =~ "para-10"

      # Deeply nested nodes also truncate under limit
      deep_doc =
        Enum.reduce(1..15, p(["leaf"]), fn _, inner -> blockquote([inner]) end)
        |> then(fn nested -> elem(doc([nested]), 0) end)

      deep_limited = inspect(deep_doc, limit: 3)
      assert deep_limited =~ "..."
      refute deep_limited =~ "leaf"

      # Long text node respects printable_limit
      schema = test_schema()
      long_text = Schema.text(schema, String.duplicate("x", 200))
      short_inspect = inspect(long_text, printable_limit: 10)
      assert short_inspect =~ "..."
      assert byte_size(short_inspect) < 40
    end

    test "Fragment, Mark, Slice, ResolvedPos, and NodeRange inspect respect limit and printable_limit" do
      paragraphs = for i <- 1..20, do: p(["item-#{i}"])
      {large_doc, _} = doc(paragraphs)

      frag_limited = inspect(large_doc.content, limit: 3)
      assert frag_limited =~ "..."
      refute frag_limited =~ "item-20"

      slice = Node.slice(large_doc, 0, large_doc.content.size)
      slice_limited = inspect(slice, limit: 2)
      assert slice_limited =~ "..."
      assert slice_limited =~ "(0,0)"
      refute slice_limited =~ "item-20"

      schema = test_schema()

      long_link =
        MarkType.create(schema.marks["link"], %{
          "href" => "https://example.com/" <> String.duplicate("a", 100),
          "title" => "Title"
        })

      mark_limited = inspect(long_link, limit: 1)
      assert mark_limited =~ "link("
      assert mark_limited =~ "..."

      mark_printable = inspect(long_link, printable_limit: 12)
      assert mark_printable =~ "..."
      assert byte_size(mark_printable) < 80

      deep_doc =
        Enum.reduce(1..8, p(["leaf"]), fn _, inner -> blockquote([inner]) end)
        |> then(fn nested -> elem(doc([nested]), 0) end)

      rpos = Node.resolve(deep_doc, 10)
      assert inspect(rpos, limit: 2) =~ "..."
      assert inspect(rpos, limit: 2) == "blockquote_0/blockquote_0/...:1"

      rpos_end = Node.resolve(deep_doc, 12)
      range = ProsemirrorEx.Model.ResolvedPos.block_range(rpos, rpos_end)
      assert inspect(range, limit: 2) =~ "..."
    end

    test "Schema inspect produces concise summary instead of dumping raw DFA states" do
      basic = ProsemirrorEx.Schema.Basic.schema()
      expected = "#ProsemirrorEx.Model.Schema<top: \"doc\", nodes: 9, marks: 4>"

      assert inspect(basic) == expected
      assert inspect(basic, limit: :infinity) == expected
      assert byte_size(inspect(basic, limit: :infinity)) < 100

      # Minimal subschema with top_node_type: nil
      node_subschema = basic.nodes["paragraph"].schema

      assert inspect(node_subschema) ==
               "#ProsemirrorEx.Model.Schema<top: nil, nodes: 1, marks: 0>"

      # Malformed schema struct never crashes inspect/1
      malformed = %Schema{nodes: nil, marks: nil, top_node_type: :bad}
      assert inspect(malformed) == "#ProsemirrorEx.Model.Schema<top: nil, nodes: 0, marks: 0>"
    end

    test "Node inspect includes non-empty sorted attrs and guards type: nil" do
      schema = ProsemirrorEx.Schema.Basic.schema()
      heading = Schema.node(schema, "heading", %{"level" => 2}, [Schema.text(schema, "Title")])
      assert inspect(heading) == ~s|heading[level=2]("Title")|

      image = Schema.node(schema, "image", %{"src" => "a.png", "title" => "Pic", "alt" => "A"})
      assert inspect(image) == ~s|image[alt="A", src="a.png", title="Pic"]|

      nil_type_node = %Node{type: nil}
      assert inspect(nil_type_node) == "#ProsemirrorEx.Model.Node<type: nil>"
    end

    test "Mark inspect and String.Chars sort attribute keys deterministically" do
      schema = ProsemirrorEx.Schema.Basic.schema()

      link_mark =
        MarkType.create(schema.marks["link"], %{
          "title" => "Example",
          "href" => "https://example.com"
        })

      assert inspect(link_mark) == ~s|link(href="https://example.com", title="Example")|
      assert Kernel.to_string(link_mark) == ~s|link(href="https://example.com", title="Example")|
    end

    test "compact Inspect for NodeType, MarkType, ContentMatch, Transform, and Mapping" do
      schema = ProsemirrorEx.Schema.Basic.schema()

      nt_str = inspect(schema.nodes["paragraph"], limit: :infinity)
      assert nt_str == ~s|#ProsemirrorEx.Model.NodeType<"paragraph", kind: textblock>|
      assert byte_size(nt_str) < 100

      mt_str = inspect(schema.marks["em"], limit: :infinity)
      assert mt_str =~ "#ProsemirrorEx.Model.MarkType<\"em\", rank: "
      assert byte_size(mt_str) < 100

      cm_str = inspect(schema.nodes["paragraph"].content_match, limit: :infinity)
      assert cm_str =~ "#ProsemirrorEx.Model.ContentMatch<valid_end: true, edges: "
      assert cm_str =~ "\"text\""
      assert byte_size(cm_str) < 150

      doc_node =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "hi")])
        ])

      tr =
        ProsemirrorEx.Transform.new(doc_node)
        |> ProsemirrorEx.Transform.insert(3, Schema.text(schema, "!"))

      tr_str = inspect(tr, limit: :infinity)
      assert tr_str == ~s|#ProsemirrorEx.Transform<steps: 1, doc: doc(paragraph("hi!"))>|

      map_str = inspect(tr.mapping, limit: :infinity)
      assert map_str == "#ProsemirrorEx.Transform.Mapping<maps: 1, range: 0..1, mirrors: 0>"
    end
  end

  describe "String.Chars protocol" do
    test "Node to_string produces debug string" do
      {doc_node, _} = doc([p(["hello"])])
      result = Kernel.to_string(doc_node)
      assert result =~ "doc"
      assert result =~ "paragraph"
    end

    test "Fragment to_string for empty fragment" do
      result = Kernel.to_string(Fragment.empty())
      assert result == "<fragment>"
    end

    test "Fragment to_string for non-empty fragment" do
      {doc_node, _} = doc([p(["hello"]), p(["world"])])
      result = Kernel.to_string(doc_node.content)
      assert is_binary(result)
      assert result =~ "paragraph"
      assert result =~ "hello"
      assert result =~ "world"
    end

    test "Fragment string interpolation for non-empty fragment" do
      {doc_node, _} = doc([p(["test"])])
      result = "#{doc_node.content}"
      assert result =~ "paragraph"
      assert result =~ "test"
    end

    test "Slice to_string" do
      {doc_node, _} = doc([p(["hello"])])
      slice = Node.slice(doc_node, 1, 6)
      result = Kernel.to_string(slice)
      assert is_binary(result)
    end

    test "Mark, ResolvedPos, and NodeRange to_string" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"])
      assert Kernel.to_string(em_mark) == "em"

      {doc_node, _} = doc([p(["hello"])])
      r1 = Node.resolve(doc_node, 2)
      r2 = Node.resolve(doc_node, 4)
      range = ProsemirrorEx.Model.ResolvedPos.block_range(r1, r2)

      assert Kernel.to_string(r1) == "paragraph_0:1"
      assert Kernel.to_string(range) =~ "<NodeRange"
    end
  end

  describe "JSON.Encoder protocol" do
    test "Node JSON.encode! produces valid JSON" do
      {doc_node, _} = doc([p(["hello"])])
      json_str = JSON.encode!(doc_node)
      decoded = JSON.decode!(json_str)
      assert decoded["type"] == "doc"
      assert is_list(decoded["content"])
    end

    test "Node JSON round-trip preserves structure" do
      {doc_node, _} = doc([p(["hello", em(["world"])])])
      json_str = JSON.encode!(doc_node)
      decoded = JSON.decode!(json_str)
      round_tripped = Node.from_json(test_schema(), decoded)
      assert Node.eq(doc_node, round_tripped)
    end

    test "Fragment JSON.encode! produces valid JSON" do
      {doc_node, _} = doc([p(["hello"]), p(["world"])])
      json_str = JSON.encode!(doc_node.content)
      decoded = JSON.decode!(json_str)
      assert is_list(decoded)
      assert length(decoded) == 2
    end

    test "empty Fragment JSON.encode! produces null" do
      json_str = JSON.encode!(Fragment.empty())
      assert json_str == "null"

      assert Fragment.eq(
               Fragment.from_json(test_schema(), JSON.decode!(json_str)),
               Fragment.empty()
             )
    end

    test "Mark JSON.encode! produces valid JSON" do
      schema = test_schema()
      em_mark = MarkType.create(schema.marks["em"])
      json_str = JSON.encode!(em_mark)
      decoded = JSON.decode!(json_str)
      assert decoded == %{"type" => "em"}
    end

    test "Mark with attrs JSON.encode!" do
      schema = test_schema()

      link_mark =
        MarkType.create(schema.marks["link"], %{"href" => "https://example.com", "title" => nil})

      json_str = JSON.encode!(link_mark)
      decoded = JSON.decode!(json_str)
      assert decoded["type"] == "link"
      assert decoded["attrs"]["href"] == "https://example.com"
    end

    test "Slice JSON.encode! produces valid JSON" do
      {doc_node, _} = doc([p(["hello"]), p(["world"])])
      slice = Node.slice(doc_node, 0, 7)
      json_str = JSON.encode!(slice)
      decoded = JSON.decode!(json_str)
      assert is_map(decoded)
    end

    test "empty Slice JSON.encode! produces null" do
      json_str = JSON.encode!(Slice.empty())
      assert json_str == "null"
      assert Slice.eq(Slice.from_json(test_schema(), JSON.decode!(json_str)), Slice.empty())
    end

    test "complex document JSON round-trip via JSON.encode!" do
      {doc_node, _} =
        doc([
          p(["Hello "]),
          blockquote([p(["quoted"])]),
          p([em(["italic"]), strong(["bold"])])
        ])

      json_str = JSON.encode!(doc_node)
      decoded = JSON.decode!(json_str)
      round_tripped = Node.from_json(test_schema(), decoded)
      assert Node.eq(doc_node, round_tripped)
    end
  end
end
