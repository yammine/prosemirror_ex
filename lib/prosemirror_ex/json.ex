defmodule ProsemirrorEx.JSON do
  @moduledoc """
  Zero-dependency JSON adapter for `ProsemirrorEx`.

  Uses Elixir's built-in `JSON` module by default (Elixir 1.18+).

  You can override the JSON library explicitly via application configuration
  (for example, to plug in a custom encoder or NIF):

      config :prosemirror_ex, :json_library, MyApp.CustomJSON

  Any configured library must implement `encode!/1` and `decode!/1` (and
  optionally `encode/1`, `encode_to_iodata/1`, `encode_to_iodata!/1`, and
  `decode/1`).
  """

  @doc """
  Returns the configured JSON library module, defaulting to Elixir's built-in `JSON`.
  """
  @spec library() :: module()
  def library do
    case Application.get_env(:prosemirror_ex, :json_library) do
      nil ->
        Elixir.JSON

      mod when is_atom(mod) ->
        if function_exported?(mod, :__info__, 1) or Code.ensure_loaded?(mod) do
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
      try do
        {:ok, lib.encode!(term)}
      rescue
        e -> {:error, e}
      end
    end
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
        try do
          {:ok, lib.encode_to_iodata!(term)}
        rescue
          e -> {:error, e}
        end

      function_exported?(lib, :encode, 1) ->
        lib.encode(term)

      true ->
        try do
          {:ok, lib.encode!(term)}
        rescue
          e -> {:error, e}
        end
    end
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

    case to_binary(input) do
      {:ok, binary} ->
        if function_exported?(lib, :decode, 1) do
          lib.decode(binary)
        else
          try do
            {:ok, lib.decode!(binary)}
          rescue
            e -> {:error, e}
          end
        end

      {:error, _} = err ->
        err
    end
  end

  defp to_binary(input) when is_binary(input), do: {:ok, input}

  defp to_binary(input) when is_list(input) do
    {:ok, IO.iodata_to_binary(input)}
  rescue
    e in ArgumentError -> {:error, {:invalid_input, Exception.message(e)}}
  end

  @doc """
  Decodes JSON iodata or binary into Elixir terms, raising on error.
  """
  @spec decode!(iodata()) :: term()
  def decode!(input) when is_binary(input) or is_list(input) do
    binary = if is_binary(input), do: input, else: IO.iodata_to_binary(input)
    library().decode!(binary)
  end
end
