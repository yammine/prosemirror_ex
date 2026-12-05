if Code.ensure_loaded?(Ecto.Changeset) do
  defmodule ProsemirrorEx.Ecto.CustomJsonLibraryTest do
    use ExUnit.Case, async: false

    alias Ecto.Changeset
    alias ProsemirrorEx.Ecto.{Validation, Validators}
    alias ProsemirrorEx.Model.Schema
    alias ProsemirrorEx.Schema.Basic

    defmodule PlainMapOnlyJSON do
      @moduledoc false
      # Simulates a custom :json_library (e.g. a NIF or Jason without a custom protocol)
      # that only encodes plain JSON terms and rejects %ProsemirrorEx.Model.Node{} structs.
      def encode!(%_{} = struct) do
        raise ArgumentError, "cannot encode struct #{inspect(struct.__struct__)}"
      end

      def encode!(term) do
        Elixir.JSON.encode!(term)
      end

      def decode!(binary) do
        Elixir.JSON.decode!(binary)
      end
    end

    defmodule CustomJsonArticle do
      use Ecto.Schema

      embedded_schema do
        field(:content, :map)
      end
    end

    setup do
      prev = Application.get_env(:prosemirror_ex, :json_library)
      Application.put_env(:prosemirror_ex, :json_library, PlainMapOnlyJSON)

      on_exit(fn ->
        if prev == nil do
          Application.delete_env(:prosemirror_ex, :json_library)
        else
          Application.put_env(:prosemirror_ex, :json_library, prev)
        end
      end)

      :ok
    end

    test "validate_max_bytes/2 encodes %Node{} via Node.to_json/1 under a custom :json_library" do
      schema = Basic.schema()

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "paragraph", nil, [Schema.text(schema, "Hello custom JSON")])
        ])

      assert :ok == Validation.validate_max_bytes(doc, 10_000)

      assert {:error, :max_bytes_exceeded, _msg, meta} = Validation.validate_max_bytes(doc, 5)
      assert meta[:max_bytes] == 5
      assert is_integer(meta[:size]) and meta[:size] > 5

      assert is_binary(ProsemirrorEx.Ecto.Type.form_value(doc))

      cs_ok =
        %CustomJsonArticle{}
        |> Changeset.change()
        |> Changeset.put_change(:content, doc)
        |> Validators.validate_max_bytes(:content, 10_000)

      assert cs_ok.valid?

      cs_too_big =
        %CustomJsonArticle{}
        |> Changeset.change()
        |> Changeset.put_change(:content, doc)
        |> Validators.validate_max_bytes(:content, 5)

      refute cs_too_big.valid?
      assert {:content, {msg, meta}} = List.keyfind(cs_too_big.errors, :content, 0)
      assert msg =~ "exceeds maximum size"
      assert meta[:validation] == :prosemirror_max_bytes
    end
  end
end
