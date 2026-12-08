defmodule ProsemirrorEx.JSONTest do
  use ExUnit.Case, async: false

  alias ProsemirrorEx.JSON, as: PmJSON
  alias ProsemirrorEx.Model.{Fragment, MarkType, Node, Schema, Slice}
  alias ProsemirrorEx.Schema.Basic

  alias ProsemirrorEx.Transform.{
    AddMarkStep,
    AddNodeMarkStep,
    AttrStep,
    DocAttrStep,
    RemoveMarkStep,
    RemoveNodeMarkStep,
    ReplaceAroundStep,
    ReplaceStep,
    Step
  }

  defmodule MinimalJsonLib do
    def encode!(term), do: Elixir.JSON.encode!(term)
    def decode!(binary), do: Elixir.JSON.decode!(binary)
  end

  setup do
    prev = Application.get_env(:prosemirror_ex, :json_library)

    on_exit(fn ->
      if is_nil(prev) do
        Application.delete_env(:prosemirror_ex, :json_library)
      else
        Application.put_env(:prosemirror_ex, :json_library, prev)
      end
    end)

    Application.delete_env(:prosemirror_ex, :json_library)
    :ok
  end

  describe "library selection" do
    test "defaults to stdlib JSON" do
      assert PmJSON.library() == Elixir.JSON
    end

    test "respects explicit :json_library application config" do
      Application.put_env(:prosemirror_ex, :json_library, MinimalJsonLib)
      assert PmJSON.library() == MinimalJsonLib

      Application.put_env(:prosemirror_ex, :json_library, Elixir.JSON)
      assert PmJSON.library() == Elixir.JSON
    end

    test "raises ArgumentError for unloaded or invalid :json_library config" do
      Application.put_env(:prosemirror_ex, :json_library, ProsemirrorEx.NonExistentJsonLib)

      assert_raise ArgumentError, ~r/not available/, fn ->
        PmJSON.library()
      end

      Application.put_env(:prosemirror_ex, :json_library, "NotAModule")

      assert_raise ArgumentError, ~r/Invalid :prosemirror_ex :json_library/, fn ->
        PmJSON.library()
      end
    end

    test "encode/1, encode_to_iodata/1, and decode/1 raise ArgumentError on misconfigured :json_library" do
      for bad_lib <- [ProsemirrorEx.NonExistentJsonLib, "NotAModule"] do
        Application.put_env(:prosemirror_ex, :json_library, bad_lib)

        assert_raise ArgumentError, fn -> PmJSON.encode(%{"a" => 1}) end
        assert_raise ArgumentError, fn -> PmJSON.encode_to_iodata(%{"a" => 1}) end
        assert_raise ArgumentError, fn -> PmJSON.decode("{}") end
      end
    end

    test "decode/1 returns {:error, {:invalid_input, reason}} on invalid iodata across backends" do
      for backend <- [:default, Elixir.JSON, MinimalJsonLib] do
        case backend do
          :default -> Application.delete_env(:prosemirror_ex, :json_library)
          mod -> Application.put_env(:prosemirror_ex, :json_library, mod)
        end

        assert {:error, {:invalid_input, reason}} = PmJSON.decode([:not_iodata])
        assert is_binary(reason)

        assert_raise ArgumentError, fn ->
          PmJSON.decode!([:not_iodata])
        end
      end
    end
  end

  describe "encode/decode API across backends" do
    for backend <- [:default, Elixir.JSON, MinimalJsonLib] do
      test "round-trips maps, lists, iodata, and handles errors with #{inspect(backend)}" do
        case unquote(backend) do
          :default -> Application.delete_env(:prosemirror_ex, :json_library)
          mod -> Application.put_env(:prosemirror_ex, :json_library, mod)
        end

        payload = %{"type" => "doc", "version" => 1, "tags" => ["a", "b"], "empty" => nil}

        assert {:ok, encoded} = PmJSON.encode(payload)
        assert is_binary(encoded)
        assert PmJSON.encode!(payload) == encoded

        assert {:ok, iodata} = PmJSON.encode_to_iodata(payload)
        assert IO.iodata_to_binary(iodata) == encoded
        assert IO.iodata_to_binary(PmJSON.encode_to_iodata!(payload)) == encoded

        assert {:ok, ^payload} = PmJSON.decode(encoded)
        assert PmJSON.decode!(encoded) == payload

        # Also accepts iodata lists
        assert {:ok, ^payload} = PmJSON.decode([iodata])
        assert PmJSON.decode!([iodata]) == payload

        # Invalid JSON decoding returns {:error, _} and raises on decode!
        assert {:error, _} = PmJSON.decode("{invalid")
        assert catch_error(PmJSON.decode!("{invalid")) != nil

        # Non-encodable terms return {:error, _} and raise on encode!/encode_to_iodata!
        assert {:error, _} = PmJSON.encode({1, 2})
        assert {:error, _} = PmJSON.encode_to_iodata({1, 2})
        assert {:error, _} = PmJSON.encode(<<255>>)
        assert catch_error(PmJSON.encode!({1, 2})) != nil
        assert catch_error(PmJSON.encode_to_iodata!({1, 2})) != nil
      end
    end
  end

  describe "JSON.Encoder for Model and Step structs" do
    test "encodes Model structs and all 8 Step structs to wire JSON" do
      schema = Basic.schema()
      em = MarkType.create(schema.marks["em"])

      link =
        MarkType.create(schema.marks["link"], %{
          "href" => "https://example.com",
          "title" => "Example"
        })

      text_node = Schema.text(schema, "hello", [em, link])
      p = Schema.node(schema, "paragraph", nil, [text_node])
      h = Schema.node(schema, "heading", %{"level" => 2}, [Schema.text(schema, "Title")])
      doc = Schema.node(schema, "doc", nil, [h, p])
      slice = Node.slice(doc, 0, 7)

      assert Elixir.JSON.encode!(Fragment.empty()) == "null"
      assert Elixir.JSON.encode!(Slice.empty()) == "null"

      expected_pairs = [
        {doc, Node.to_json(doc)},
        {doc.content, Fragment.to_json(doc.content)},
        {Fragment.empty(), nil},
        {em, ProsemirrorEx.Model.Mark.to_json(em)},
        {link, ProsemirrorEx.Model.Mark.to_json(link)},
        {slice, Slice.to_json(slice)},
        {Slice.empty(), nil},
        {ReplaceStep.new(1, 3, slice, true), Step.to_json(ReplaceStep.new(1, 3, slice, true))},
        {ReplaceStep.new(1, 3, Slice.empty()),
         Step.to_json(ReplaceStep.new(1, 3, Slice.empty()))},
        {ReplaceAroundStep.new(0, 7, 1, 6, slice, 1, true),
         Step.to_json(ReplaceAroundStep.new(0, 7, 1, 6, slice, 1, true))},
        {AddMarkStep.new(1, 5, em), Step.to_json(AddMarkStep.new(1, 5, em))},
        {RemoveMarkStep.new(1, 5, link), Step.to_json(RemoveMarkStep.new(1, 5, link))},
        {AddNodeMarkStep.new(1, em), Step.to_json(AddNodeMarkStep.new(1, em))},
        {RemoveNodeMarkStep.new(1, em), Step.to_json(RemoveNodeMarkStep.new(1, em))},
        {AttrStep.new(0, "level", 3), Step.to_json(AttrStep.new(0, "level", 3))},
        {DocAttrStep.new("title", "Doc"), Step.to_json(DocAttrStep.new("title", "Doc"))}
      ]

      for {item, expected_json} <- expected_pairs do
        encoded = Elixir.JSON.encode!(item)
        assert Elixir.JSON.decode!(encoded) == expected_json
      end
    end
  end
end
