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
    ReplaceStep
  }

  defmodule MinimalJsonLib do
    def encode!(term) do
      if Code.ensure_loaded?(Elixir.JSON) do
        Elixir.JSON.encode!(term)
      else
        Jason.encode!(term)
      end
    end

    def decode!(binary) do
      if Code.ensure_loaded?(Elixir.JSON) do
        Elixir.JSON.decode!(binary)
      else
        Jason.decode!(binary)
      end
    end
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
    test "defaults to stdlib JSON on Elixir 1.18+ and Jason on Elixir 1.17" do
      if Code.ensure_loaded?(Elixir.JSON) do
        assert PmJSON.library() == Elixir.JSON
      else
        assert PmJSON.library() == Jason
      end
    end

    test "respects explicit :json_library application config" do
      Application.put_env(:prosemirror_ex, :json_library, Jason)
      assert PmJSON.library() == Jason

      if Code.ensure_loaded?(Elixir.JSON) do
        Application.put_env(:prosemirror_ex, :json_library, Elixir.JSON)
        assert PmJSON.library() == Elixir.JSON
      end
    end

    test "raises ArgumentError for unloaded or invalid :json_library config" do
      Application.put_env(:prosemirror_ex, :json_library, ProsemirrorEx.NonExistentJsonLib)

      assert_raise ArgumentError, ~r/not available/, fn ->
        PmJSON.library()
      end

      Application.put_env(:prosemirror_ex, :json_library, "Jason")

      assert_raise ArgumentError, ~r/Invalid :prosemirror_ex :json_library/, fn ->
        PmJSON.library()
      end
    end
  end

  describe "encode/decode API across backends" do
    for backend <- [:default, Jason, MinimalJsonLib] do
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

  if Code.ensure_loaded?(Elixir.JSON) and Code.ensure_loaded?(Jason) do
    describe "JSON.Encoder and Jason.Encoder parity" do
      test "produces identical JSON for Model structs and all 8 Step structs" do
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
        assert Jason.encode!(Fragment.empty()) == "null"
        assert Elixir.JSON.encode!(Slice.empty()) == "null"
        assert Jason.encode!(Slice.empty()) == "null"

        structs = [
          doc,
          doc.content,
          Fragment.empty(),
          em,
          link,
          slice,
          Slice.empty(),
          ReplaceStep.new(1, 3, slice, true),
          ReplaceStep.new(1, 3, Slice.empty()),
          ReplaceAroundStep.new(0, 7, 1, 6, slice, 1, true),
          AddMarkStep.new(1, 5, em),
          RemoveMarkStep.new(1, 5, link),
          AddNodeMarkStep.new(1, em),
          RemoveNodeMarkStep.new(1, em),
          AttrStep.new(0, "level", 3),
          DocAttrStep.new("title", "Doc")
        ]

        for item <- structs do
          stdlib_json = Elixir.JSON.encode!(item)
          jason_json = Jason.encode!(item)

          assert stdlib_json == jason_json,
                 "Expected identical JSON for #{inspect(item.__struct__)}, got:\nJSON:  #{stdlib_json}\nJason: #{jason_json}"

          assert Elixir.JSON.decode!(stdlib_json) == Jason.decode!(jason_json)
        end
      end
    end
  end
end
