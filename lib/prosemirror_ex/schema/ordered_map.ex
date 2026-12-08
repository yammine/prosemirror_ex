defmodule ProsemirrorEx.Schema.OrderedMap do
  @moduledoc """
  Persistent ordered key-value map preserving insertion order, modeled after
  JS ProseMirror's [`orderedmap`](https://github.com/marijnh/orderedmap).

  Useful for building and customizing `ProsemirrorEx.Model.Schema` node and
  mark specifications where declaration order is significant (e.g., default
  block type selection and `MarkType.rank`).

  Implements `@behaviour Access` (`om[key]`, `get_in/2`, `pop_in/2`),
  `Enumerable` (yielding `{key, value}` pairs, so an `%OrderedMap{}` can be
  passed directly to `ProsemirrorEx.Model.Schema.new/1` or `Enum` functions),
  `Collectable` (`Enum.into/2`, `for ..., into: OrderedMap.new()`), and
  `Inspect`.

  ## Examples

      iex> alias ProsemirrorEx.Schema.OrderedMap
      iex> map = OrderedMap.from([{"a", 1}, {"c", 3}]) |> OrderedMap.add_before("c", "b", 2)
      iex> OrderedMap.keys(map)
      ["a", "b", "c"]
      iex> map["b"]
      2
  """

  @behaviour Access

  @type key :: term()
  @type value :: term()
  @type entry :: {key(), value()}
  @type input :: t() | [entry()] | map() | nil

  @opaque t :: %__MODULE__{entries: [entry()]}

  defstruct entries: []

  @doc """
  Returns an empty `OrderedMap`.
  """
  @spec new() :: t()
  def new do
    %__MODULE__{entries: []}
  end

  @doc """
  Creates an `OrderedMap` from an existing `OrderedMap`, `{key, value}` list,
  plain map, or `nil`.
  """
  @spec new(input()) :: t()
  def new(input), do: from(input)

  @doc """
  Builds an `OrderedMap` from an `%OrderedMap{}`, a list of `{key, value}`
  tuples, a plain map, or `nil`.

  Duplicate keys in a tuple list are collapsed to the first-seen position with
  the latest value. Raises `ArgumentError` for invalid inputs.
  """
  @spec from(input()) :: t()
  def from(%__MODULE__{} = om), do: om
  def from(nil), do: new()

  def from(entries) when is_list(entries) do
    Enum.reduce(entries, new(), fn
      {key, val}, acc ->
        update(acc, key, val)

      other, _acc ->
        raise ArgumentError,
              "Expected {key, value} tuple in OrderedMap.from/1, got: #{inspect(other)}"
    end)
  end

  def from(map) when is_map(map) and not is_struct(map) do
    %__MODULE__{entries: Map.to_list(map)}
  end

  def from(other) do
    raise ArgumentError,
          "Expected OrderedMap, list of {key, value} tuples, map, or nil, got: #{inspect(other)}"
  end

  @doc """
  Returns the value associated with `key`, or `default` (`nil`) if absent.
  """
  @spec get(t(), key(), term()) :: term()
  def get(%__MODULE__{entries: entries}, key, default \\ nil) do
    case List.keyfind(entries, key, 0) do
      {^key, val} -> val
      nil -> default
    end
  end

  @doc """
  Returns `true` if `key` is present in the `OrderedMap`.
  """
  @spec has_key?(t(), key()) :: boolean()
  def has_key?(%__MODULE__{entries: entries}, key) do
    List.keymember?(entries, key, 0)
  end

  @doc """
  Updates the value for `key`, optionally renaming it to `new_key`.

  When `key` exists, its value is replaced in place (and if `new_key` is
  non-nil and different from `key`, any existing entry with `new_key` is
  removed first). When `key` is absent, `{new_key || key, value}` is appended
  at the end.
  """
  @spec update(t(), key(), value(), key() | nil) :: t()
  def update(%__MODULE__{} = om, key, value, new_key \\ nil) do
    target_key = if is_nil(new_key), do: key, else: new_key

    om =
      if target_key != key do
        remove(om, target_key)
      else
        om
      end

    case List.keyfind(om.entries, key, 0) do
      {^key, _old} ->
        %__MODULE__{entries: List.keyreplace(om.entries, key, 0, {target_key, value})}

      nil ->
        %__MODULE__{entries: om.entries ++ [{target_key, value}]}
    end
  end

  @doc """
  Sets `key` to `value`, updating in place if present or appending if absent.
  """
  @spec put(t(), key(), value()) :: t()
  def put(%__MODULE__{} = om, key, value), do: update(om, key, value)

  @doc """
  Removes `key` from the `OrderedMap` if present.
  """
  @spec remove(t(), key()) :: t()
  def remove(%__MODULE__{entries: entries} = om, key) do
    if List.keymember?(entries, key, 0) do
      %__MODULE__{entries: List.keydelete(entries, key, 0)}
    else
      om
    end
  end

  @doc """
  Inserts `{key, value}` at the start of the `OrderedMap`.

  If `key` already exists, it is removed from its previous position first.
  """
  @spec add_to_start(t(), key(), value()) :: t()
  def add_to_start(%__MODULE__{} = om, key, value) do
    without = remove(om, key)
    %__MODULE__{entries: [{key, value} | without.entries]}
  end

  @doc """
  Inserts `{key, value}` at the end of the `OrderedMap`.

  If `key` already exists, it is removed from its previous position first.
  """
  @spec add_to_end(t(), key(), value()) :: t()
  def add_to_end(%__MODULE__{} = om, key, value) do
    without = remove(om, key)
    %__MODULE__{entries: without.entries ++ [{key, value}]}
  end

  @doc """
  Inserts `{key, value}` immediately before `place`.

  If `key` already exists, it is removed from its previous position first.
  If `place` is not found, `{key, value}` is appended at the end.
  """
  @spec add_before(t(), key(), key(), value()) :: t()
  def add_before(%__MODULE__{} = om, place, key, value) do
    without = remove(om, key)

    case Enum.find_index(without.entries, fn {k, _v} -> k == place end) do
      nil ->
        %__MODULE__{entries: without.entries ++ [{key, value}]}

      idx ->
        %__MODULE__{entries: List.insert_at(without.entries, idx, {key, value})}
    end
  end

  @doc """
  Inserts `{key, value}` immediately after `place`.

  If `key` already exists, it is removed from its previous position first.
  If `place` is not found, `{key, value}` is appended at the end.
  """
  @spec add_after(t(), key(), key(), value()) :: t()
  def add_after(%__MODULE__{} = om, place, key, value) do
    without = remove(om, key)

    case Enum.find_index(without.entries, fn {k, _v} -> k == place end) do
      nil ->
        %__MODULE__{entries: without.entries ++ [{key, value}]}

      idx ->
        %__MODULE__{entries: List.insert_at(without.entries, idx + 1, {key, value})}
    end
  end

  @doc """
  Prepends all entries from `other` (an `OrderedMap`, `{key, value}` list, map,
  or `nil`), overriding any existing keys without creating duplicates.
  """
  @spec prepend(t(), input()) :: t()
  def prepend(%__MODULE__{} = om, other) do
    other_om = from(other)

    case other_om.entries do
      [] -> om
      other_entries -> %__MODULE__{entries: other_entries ++ subtract(om, other_om).entries}
    end
  end

  @doc """
  Appends all entries from `other` (an `OrderedMap`, `{key, value}` list, map,
  or `nil`), overriding any existing keys without creating duplicates.
  """
  @spec append(t(), input()) :: t()
  def append(%__MODULE__{} = om, other) do
    other_om = from(other)

    case other_om.entries do
      [] -> om
      other_entries -> %__MODULE__{entries: subtract(om, other_om).entries ++ other_entries}
    end
  end

  @doc """
  Returns an `OrderedMap` containing the entries from `om` whose keys are not
  present in `other`.
  """
  @spec subtract(t(), input()) :: t()
  def subtract(%__MODULE__{entries: entries} = om, other) do
    other_om = from(other)

    case other_om.entries do
      [] ->
        om

      other_entries ->
        drop_keys = MapSet.new(other_entries, &elem(&1, 0))
        %__MODULE__{entries: Enum.reject(entries, fn {k, _v} -> MapSet.member?(drop_keys, k) end)}
    end
  end

  @doc """
  Calls `fun.(key, value)` for each entry in order, returning `:ok`.
  """
  @spec for_each(t(), (key(), value() -> any())) :: :ok
  def for_each(%__MODULE__{entries: entries}, fun) when is_function(fun, 2) do
    Enum.each(entries, fn {k, v} -> fun.(k, v) end)
  end

  @doc """
  Returns the entries as an ordered list of `{key, value}` tuples.
  """
  @spec to_list(t()) :: [entry()]
  def to_list(%__MODULE__{entries: entries}), do: entries

  @doc """
  Converts the `OrderedMap` to a plain Elixir `map`.
  """
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{entries: entries}), do: Map.new(entries)

  @doc """
  Returns the ordered list of keys.
  """
  @spec keys(t()) :: [key()]
  def keys(%__MODULE__{entries: entries}), do: Enum.map(entries, &elem(&1, 0))

  @doc """
  Returns the ordered list of values.
  """
  @spec values(t()) :: [value()]
  def values(%__MODULE__{entries: entries}), do: Enum.map(entries, &elem(&1, 1))

  @doc """
  Returns the number of entries in the `OrderedMap`.
  """
  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{entries: entries}), do: length(entries)

  # ── Access behaviour ──────────────────────────────────────────────────

  @impl Access
  def fetch(%__MODULE__{entries: entries}, key) do
    case List.keyfind(entries, key, 0) do
      {^key, val} -> {:ok, val}
      nil -> :error
    end
  end

  @impl Access
  def get_and_update(%__MODULE__{} = om, key, fun) when is_function(fun, 1) do
    current = get(om, key, nil)

    case fun.(current) do
      {get_value, new_value} ->
        {get_value, update(om, key, new_value)}

      :pop ->
        pop(om, key)

      other ->
        raise "the given function must return a two-element tuple or :pop, got: #{inspect(other)}"
    end
  end

  @impl Access
  def pop(%__MODULE__{} = om, key) do
    case fetch(om, key) do
      {:ok, val} -> {val, remove(om, key)}
      :error -> {nil, om}
    end
  end

  defimpl Enumerable do
    alias ProsemirrorEx.Schema.OrderedMap

    def count(om), do: {:ok, OrderedMap.size(om)}

    def member?(_om, _element), do: {:error, __MODULE__}

    def slice(_om), do: {:error, __MODULE__}

    def reduce(om, acc, fun) do
      Enumerable.List.reduce(OrderedMap.to_list(om), acc, fun)
    end
  end

  defimpl Collectable do
    alias ProsemirrorEx.Schema.OrderedMap

    def into(original) do
      collector_fun = fn
        om_acc, {:cont, {key, value}} ->
          OrderedMap.put(om_acc, key, value)

        _om_acc, {:cont, other} ->
          raise ArgumentError,
                "Expected {key, value} tuple when collecting into OrderedMap, got: #{inspect(other)}"

        om_acc, :done ->
          om_acc

        _om_acc, :halt ->
          :ok
      end

      {original, collector_fun}
    end
  end

  defimpl Inspect do
    import Inspect.Algebra

    alias ProsemirrorEx.Schema.OrderedMap

    def inspect(om, %Inspect.Opts{} = opts) do
      opts = %Inspect.Opts{opts | charlists: :as_lists}

      container_doc(
        "#ProsemirrorEx.Schema.OrderedMap<[",
        OrderedMap.to_list(om),
        "]>",
        opts,
        &to_doc/2,
        separator: ","
      )
    end
  end
end
