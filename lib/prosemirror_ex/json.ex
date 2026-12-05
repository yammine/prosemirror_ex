defmodule ProsemirrorEx.JSON do
  @moduledoc """
  Zero-dependency JSON adapter for `ProsemirrorEx`.

  Automatically selects Elixir 1.18+'s built-in `JSON` module when available,
  falling back to `Jason` on Elixir 1.17.

  You can override the JSON library explicitly via application configuration:

      config :prosemirror_ex, :json_library, Jason

  Any configured library must implement `encode!/1` and `decode!/1` (and
  optionally `encode/1`, `encode_to_iodata/1`, `encode_to_iodata!/1`, and
  `decode/1`).
  """

  @doc """
  Returns the configured or auto-detected JSON library module.

  Prefers `:json_library` from `:prosemirror_ex` application config, then
  Elixir's built-in `JSON` (Elixir 1.18+), then `Jason`.
  """
  @spec library() :: module()
  def library do
    case Application.get_env(:prosemirror_ex, :json_library) do
      nil ->
        default_library()

      mod when is_atom(mod) ->
        if Code.ensure_loaded?(mod) do
          mod
        else
          raise ArgumentError,
                "Configured :prosemirror_ex :json_library #{inspect(mod)} is not available"
        end

      other ->
        raise ArgumentError,
              "Invalid :prosemirror_ex :json_library configuration: #{inspect(other)}. Expected a module."
    end
  end

  @doc """
  Encodes a term to a JSON string, returning `{:ok, binary}` or `{:error, reason}`.
  """
  @spec encode(term()) :: {:ok, String.t()} | {:error, term()}
  def encode(term) do
    lib = library()

    if function_exported?(lib, :encode, 1) do
      lib.encode(term)
    else
      {:ok, lib.encode!(term)}
    end
  rescue
    e -> {:error, e}
  end

  @doc """
  Encodes a term to a JSON string, raising on error.
  """
  @spec encode!(term()) :: String.t()
  def encode!(term) do
    library().encode!(term)
  end

  @doc """
  Encodes a term to JSON iodata, returning `{:ok, iodata}` or `{:error, reason}`.
  """
  @spec encode_to_iodata(term()) :: {:ok, iodata()} | {:error, term()}
  def encode_to_iodata(term) do
    lib = library()

    cond do
      function_exported?(lib, :encode_to_iodata, 1) ->
        lib.encode_to_iodata(term)

      function_exported?(lib, :encode_to_iodata!, 1) ->
        {:ok, lib.encode_to_iodata!(term)}

      function_exported?(lib, :encode, 1) ->
        lib.encode(term)

      true ->
        {:ok, lib.encode!(term)}
    end
  rescue
    e -> {:error, e}
  end

  @doc """
  Encodes a term to JSON iodata, raising on error.
  """
  @spec encode_to_iodata!(term()) :: iodata()
  def encode_to_iodata!(term) do
    lib = library()

    if function_exported?(lib, :encode_to_iodata!, 1) do
      lib.encode_to_iodata!(term)
    else
      lib.encode!(term)
    end
  end

  @doc """
  Decodes JSON iodata or binary into Elixir terms, returning `{:ok, term}` or
  `{:error, reason}`.
  """
  @spec decode(iodata()) :: {:ok, term()} | {:error, term()}
  def decode(input) when is_binary(input) or is_list(input) do
    lib = library()
    binary = if is_binary(input), do: input, else: IO.iodata_to_binary(input)

    if function_exported?(lib, :decode, 1) do
      lib.decode(binary)
    else
      {:ok, lib.decode!(binary)}
    end
  rescue
    e -> {:error, e}
  end

  @doc """
  Decodes JSON iodata or binary into Elixir terms, raising on error.
  """
  @spec decode!(iodata()) :: term()
  def decode!(input) when is_binary(input) or is_list(input) do
    binary = if is_binary(input), do: input, else: IO.iodata_to_binary(input)
    library().decode!(binary)
  end

  defp default_library do
    cond do
      Code.ensure_loaded?(Elixir.JSON) ->
        Elixir.JSON

      Code.ensure_loaded?(Jason) ->
        Jason

      true ->
        raise RuntimeError,
              "No JSON library available. Use Elixir 1.18+ (built-in JSON), " <>
                "add {:jason, \"~> 1.4\"} to your dependencies, or configure :prosemirror_ex, :json_library."
    end
  end
end
