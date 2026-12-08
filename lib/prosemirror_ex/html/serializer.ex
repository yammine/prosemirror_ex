defmodule ProsemirrorEx.HTML.Serializer do
  @moduledoc """
  XSS-safe ProseMirror `DOMOutputSpec` serializer producing iodata or HTML.

  Supports both JavaScript-style list `DOMOutputSpec`s (`["p", 0]`,
  `["pre", ["code", 0]]`) and Elixir-style tuple `DOMOutputSpec`s
  (`{"span", %{"class" => "mention"}, [label]}`), active-mark run coalescing
  by `MarkType.rank`, HTML5 void elements, and serialize-time URL and attribute
  sanitization for untrusted `%Node{}` structs.
  """

  alias ProsemirrorEx.HTML.Sanitizer
  alias ProsemirrorEx.Model.{Fragment, Mark, MarkType, Node, NodeType}
  alias ProsemirrorEx.Schema.{Basic, List, Tiptap}

  @basic_node_to_dom Basic.to_dom().nodes
  @basic_mark_to_dom Basic.to_dom().marks
  @list_node_to_dom List.to_dom().nodes
  @tiptap_node_to_dom Tiptap.to_dom().nodes
  @tiptap_mark_to_dom Tiptap.to_dom().marks

  @fallback_marks %{
    "strike" => ["s", 0],
    "underline" => ["u", 0],
    "subscript" => ["sub", 0],
    "superscript" => ["sup", 0]
  }

  @doc """
  Serializes a `%Node{}` or `%Fragment{}` into HTML iodata.
  """
  @spec to_iodata(Node.t() | Fragment.t(), keyword()) :: iodata()
  def to_iodata(%Node{} = node, opts) when is_list(opts) do
    cond do
      Node.is_text(node) ->
        serialize_text_with_marks(node, opts)

      node.type.name == "doc" and resolve_node_rule(node.type, opts) == nil ->
        serialize_fragment(node.content, opts)

      true ->
        serialize_single_node_with_marks(node, opts)
    end
  end

  def to_iodata(%Fragment{} = frag, opts) when is_list(opts) do
    serialize_fragment(frag, opts)
  end

  def to_iodata(other, _opts) do
    raise ArgumentError,
          "Expected a %ProsemirrorEx.Model.Node{} or %ProsemirrorEx.Model.Fragment{}, got: #{inspect(other)}"
  end

  # ── Fragment & Mark Stack Serialization ──────────────────────────────

  defp serialize_fragment(nil, _opts), do: []
  defp serialize_fragment(%Fragment{content: []}, _opts), do: []

  defp serialize_fragment(%Fragment{content: children}, opts) do
    {rev_iodata, active} =
      Enum.reduce(children, {[], []}, fn child, {acc, active} ->
        inline? = Node.is_inline(child)
        eligible = eligible_marks(child.marks || [], opts)
        keep = common_mark_prefix(active, eligible)

        {kept, to_close} = Enum.split(active, keep)
        close_io = Enum.reduce(to_close, [], fn {_m, c}, c_acc -> [c | c_acc] end)

        {open_io_rev, opened} =
          eligible
          |> Enum.drop(keep)
          |> Enum.reduce({[], []}, fn {mark, rule}, {o_acc, frames} ->
            {open_io, close_frame_io} = render_mark_spec(mark, rule, inline?, opts)
            {[open_io | o_acc], [{mark, close_frame_io} | frames]}
          end)

        child_io = serialize_node_inner(child, opts)
        next_active = kept ++ Enum.reverse(opened)
        next_acc = [child_io, Enum.reverse(open_io_rev), close_io | acc]
        {next_acc, next_active}
      end)

    trailing_close = Enum.reduce(active, [], fn {_m, c}, c_acc -> [c | c_acc] end)
    Enum.reverse([trailing_close | rev_iodata])
  end

  defp serialize_text_with_marks(%Node{} = node, opts) do
    frag = Fragment.from_array([node])
    serialize_fragment(frag, opts)
  end

  defp serialize_single_node_with_marks(%Node{marks: marks} = node, opts)
       when is_list(marks) and marks != [] do
    frag = Fragment.from_array([node])
    serialize_fragment(frag, opts)
  end

  defp serialize_single_node_with_marks(%Node{} = node, opts) do
    serialize_node_inner(node, opts)
  end

  defp eligible_marks(marks, opts) do
    Enum.flat_map(marks, fn mark ->
      case resolve_mark_rule(mark.type, opts) do
        nil -> []
        :omit -> []
        rule -> [{mark, rule}]
      end
    end)
  end

  defp common_mark_prefix(active, eligible) do
    do_common_prefix(active, eligible, 0)
  end

  defp do_common_prefix([{active_mark, _} | rest_a], [{mark, _} | rest_e], idx) do
    spanning? = mark_spanning?(mark.type)

    if spanning? and Mark.eq(active_mark, mark) do
      do_common_prefix(rest_a, rest_e, idx + 1)
    else
      idx
    end
  end

  defp do_common_prefix(_active, _eligible, idx), do: idx

  defp mark_spanning?(%MarkType{spec: spec}) when is_map(spec) do
    Map.get(spec, "spanning", Map.get(spec, :spanning, true)) != false
  end

  defp mark_spanning?(_), do: true

  # ── Node Serialization ───────────────────────────────────────────────

  defp serialize_node_inner(%Node{} = node, opts) do
    if Node.is_text(node) do
      Sanitizer.escape_html_iodata(node.text || "")
    else
      case resolve_node_rule(node.type, opts) do
        nil ->
          if Node.is_leaf(node) do
            []
          else
            serialize_fragment(node.content, opts)
          end

        rule ->
          spec = invoke_node_rule(rule, node)
          check_suspicious_array!(spec, node.attrs)
          render_node_spec(node, spec, opts)
      end
    end
  end

  defp render_node_spec(node, spec, opts) do
    case render_spec(spec, opts) do
      {:whole, io} ->
        io

      {:split, open_io, close_io} ->
        if Node.is_leaf(node) do
          raise ArgumentError,
                "Leaf node #{node.type.name} cannot have a content hole (0) in toDOM"
        end

        [open_io, serialize_fragment(node.content, opts), close_io]
    end
  end

  defp render_mark_spec(mark, rule, inline?, opts) do
    spec = invoke_mark_rule(rule, mark, inline?)

    case render_spec(spec, opts) do
      {:split, open_io, close_io} -> {open_io, close_io}
      {:whole, io} -> {io, []}
    end
  end

  # ── Rule Resolution ──────────────────────────────────────────────────

  defp resolve_node_rule(%NodeType{name: name, spec: spec, attrs: attrs}, opts) do
    nodes_opt = Keyword.get(opts, :nodes)

    with :not_found <- fetch_override(nodes_opt, name),
         nil <- fetch_spec_key(spec, ["toDOM", "to_dom", :toDOM, :to_dom]) do
      builtin_node_to_dom(name, attrs)
    else
      {:ok, val} -> val
      val -> val
    end
  end

  defp resolve_mark_rule(%MarkType{name: name, spec: spec}, opts) do
    marks_opt = Keyword.get(opts, :marks)

    case fetch_override(marks_opt, name) do
      {:ok, nil} ->
        :omit

      {:ok, val} ->
        val

      :not_found ->
        fetch_spec_key(spec, ["toDOM", "to_dom", :toDOM, :to_dom]) ||
          builtin_mark_to_dom(name)
    end
  end

  defp fetch_override(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, val} -> {:ok, val}
      :error -> :not_found
    end
  end

  defp fetch_override(_, _), do: :not_found

  defp fetch_spec_key(spec, keys) when is_map(spec) do
    Enum.find_value(keys, fn key -> Map.get(spec, key) end)
  end

  defp fetch_spec_key(_, _), do: nil

  defp builtin_node_to_dom("ordered_list", attrs) when is_map(attrs) do
    if Map.has_key?(attrs, "start") do
      @tiptap_node_to_dom["orderedList"]
    else
      @list_node_to_dom["ordered_list"]
    end
  end

  defp builtin_node_to_dom("orderedList", attrs) when is_map(attrs) do
    if Map.has_key?(attrs, "order") do
      @list_node_to_dom["ordered_list"]
    else
      @tiptap_node_to_dom["orderedList"]
    end
  end

  defp builtin_node_to_dom("code_block", attrs) when is_map(attrs) do
    if Map.has_key?(attrs, "language") do
      @tiptap_node_to_dom["codeBlock"]
    else
      @basic_node_to_dom["code_block"]
    end
  end

  defp builtin_node_to_dom("codeBlock", _attrs), do: @tiptap_node_to_dom["codeBlock"]

  defp builtin_node_to_dom(name, _attrs) do
    Map.get(@basic_node_to_dom, name) ||
      Map.get(@list_node_to_dom, name) ||
      Map.get(@tiptap_node_to_dom, name) ||
      table_fallback_to_dom(name)
  end

  defp table_fallback_to_dom("table"), do: ["table", ["tbody", 0]]
  defp table_fallback_to_dom(name) when name in ["table_row", "tableRow"], do: ["tr", 0]

  defp table_fallback_to_dom(name) when name in ["table_header", "tableHeader"] do
    fn node -> table_cell_to_dom("th", node) end
  end

  defp table_fallback_to_dom(name) when name in ["table_cell", "tableCell"] do
    fn node -> table_cell_to_dom("td", node) end
  end

  defp table_fallback_to_dom(_), do: nil

  defp table_cell_to_dom(tag, node) do
    attrs = node.attrs || %{}
    dom_attrs = %{}

    dom_attrs =
      case Map.get(attrs, "colspan") do
        cs when is_integer(cs) and cs > 1 -> Map.put(dom_attrs, "colspan", cs)
        _ -> dom_attrs
      end

    dom_attrs =
      case Map.get(attrs, "rowspan") do
        rs when is_integer(rs) and rs > 1 -> Map.put(dom_attrs, "rowspan", rs)
        _ -> dom_attrs
      end

    dom_attrs =
      case Map.get(attrs, "colwidth") do
        widths when is_list(widths) ->
          valid_widths = Enum.filter(widths, &(is_number(&1) and &1 >= 0))

          if valid_widths != [] do
            Map.put(dom_attrs, "data-colwidth", Enum.map_join(valid_widths, ",", &to_string/1))
          else
            dom_attrs
          end

        _ ->
          dom_attrs
      end

    if map_size(dom_attrs) == 0, do: [tag, 0], else: [tag, dom_attrs, 0]
  end

  defp builtin_mark_to_dom(name) do
    Map.get(@basic_mark_to_dom, name) ||
      Map.get(@tiptap_mark_to_dom, name) ||
      Map.get(@fallback_marks, name)
  end

  defp invoke_node_rule(fun, node) when is_function(fun, 1), do: fun.(node)

  defp invoke_node_rule({mod, fun}, node) when is_atom(mod) and is_atom(fun) do
    apply(mod, fun, [node])
  end

  defp invoke_node_rule(static_spec, _node), do: static_spec

  defp invoke_mark_rule(fun, mark, inline?) when is_function(fun, 2), do: fun.(mark, inline?)
  defp invoke_mark_rule(fun, mark, _inline?) when is_function(fun, 1), do: fun.(mark)

  defp invoke_mark_rule({mod, fun}, mark, inline?) when is_atom(mod) and is_atom(fun) do
    if function_exported?(mod, fun, 2) do
      apply(mod, fun, [mark, inline?])
    else
      apply(mod, fun, [mark])
    end
  end

  defp invoke_mark_rule(static_spec, _mark, _inline?), do: static_spec

  # ── DOMOutputSpec Rendering ──────────────────────────────────────────

  defp render_spec(0, _opts), do: {:split, [], []}

  defp render_spec(str, _opts) when is_binary(str),
    do: {:whole, Sanitizer.escape_html_iodata(str)}

  defp render_spec([tag | rest], opts) when is_binary(tag) do
    {attrs, children} = split_list_attrs(rest)
    render_element(tag, attrs, children, opts)
  end

  defp render_spec({tag}, opts) when is_binary(tag) do
    render_element(tag, %{}, [], opts)
  end

  defp render_spec({tag, 0}, opts) when is_binary(tag) do
    render_element(tag, %{}, [0], opts)
  end

  defp render_spec({tag, attrs}, opts)
       when is_binary(tag) and is_map(attrs) and not is_struct(attrs) do
    render_element(tag, attrs, [], opts)
  end

  defp render_spec({tag, children}, opts) when is_binary(tag) and is_list(children) do
    render_element(tag, %{}, children, opts)
  end

  defp render_spec({tag, child}, opts) when is_binary(tag) do
    render_element(tag, %{}, [child], opts)
  end

  defp render_spec({tag, attrs, 0}, opts)
       when is_binary(tag) and is_map(attrs) and not is_struct(attrs) do
    render_element(tag, attrs, [0], opts)
  end

  defp render_spec({tag, attrs, children}, opts)
       when is_binary(tag) and is_map(attrs) and not is_struct(attrs) and is_list(children) do
    render_element(tag, attrs, children, opts)
  end

  defp render_spec({tag, attrs, child}, opts)
       when is_binary(tag) and is_map(attrs) and not is_struct(attrs) do
    render_element(tag, attrs, [child], opts)
  end

  defp render_spec(other, _opts) do
    raise ArgumentError, "Invalid DOMOutputSpec: #{inspect(other)}"
  end

  defp split_list_attrs([attrs | children]) when is_map(attrs) and not is_struct(attrs) do
    {attrs, children}
  end

  defp split_list_attrs(children), do: {%{}, children}

  defp render_element(raw_tag, attrs, children, opts) do
    tag = extract_and_validate_tag!(raw_tag, opts)
    attr_io = render_attrs(attrs, opts)

    if Sanitizer.void_tag?(tag) do
      if Enum.any?(children, &(&1 === 0)) do
        raise ArgumentError, "Void element <#{tag}> cannot contain a content hole (0)"
      end

      suffix = if Keyword.get(opts, :xml_void_tags, false), do: "/>", else: ">"
      {:whole, ["<", tag, attr_io, suffix]}
    else
      open_tag = ["<", tag, attr_io, ">"]
      close_tag = ["</", tag, ">"]
      render_element_children(open_tag, close_tag, children, opts)
    end
  end

  defp render_element_children(open_tag, close_tag, children, opts) do
    case collect_children_specs(children, opts, [], nil, []) do
      {:whole, rev_before} ->
        {:whole, [open_tag, Enum.reverse(rev_before), close_tag]}

      {:split, rev_before, child_open, child_close, rev_after} ->
        {:split, [open_tag, Enum.reverse(rev_before), child_open],
         [child_close, Enum.reverse(rev_after), close_tag]}
    end
  end

  defp collect_children_specs([], _opts, rev_before, nil, _rev_after) do
    {:whole, rev_before}
  end

  defp collect_children_specs([], _opts, rev_before, {child_open, child_close}, rev_after) do
    {:split, rev_before, child_open, child_close, rev_after}
  end

  defp collect_children_specs([child | rest], opts, rev_before, split_pair, rev_after) do
    case render_spec(child, opts) do
      {:whole, io} when split_pair == nil ->
        collect_children_specs(rest, opts, [io | rev_before], nil, rev_after)

      {:whole, io} ->
        collect_children_specs(rest, opts, rev_before, split_pair, [io | rev_after])

      {:split, c_open, c_close} when split_pair == nil ->
        collect_children_specs(rest, opts, rev_before, {c_open, c_close}, rev_after)

      {:split, _c_open, _c_close} ->
        raise ArgumentError, "Multiple content holes (0) found in DOMOutputSpec"
    end
  end

  defp extract_and_validate_tag!(raw_tag, opts) do
    tag =
      case String.split(raw_tag, " ", parts: 2) do
        [_ns, local] -> local
        [local] -> local
      end

    unless Sanitizer.valid_tag_name?(tag) do
      raise ArgumentError, "Invalid HTML tag name in DOMOutputSpec: #{inspect(raw_tag)}"
    end

    if not Keyword.get(opts, :allow_unsafe_tags, false) and Sanitizer.dangerous_tag?(tag) do
      raise ArgumentError, "Disallowed HTML tag in DOMOutputSpec: #{inspect(tag)}"
    end

    tag
  end

  defp render_attrs(attrs, _opts) when map_size(attrs) == 0, do: []

  defp render_attrs(attrs, opts) do
    sanitize_urls? = Keyword.get(opts, :sanitize_urls, true)
    attr_opts = Keyword.put_new(opts, :strip_style_attr, true)

    attrs
    |> Enum.flat_map(fn {raw_k, raw_v} ->
      case safe_attr_key(raw_k) do
        {:ok, key} -> [{key, raw_v}]
        :error -> []
      end
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {key, raw_v} ->
      render_single_attr(key, raw_v, sanitize_urls?, attr_opts)
    end)
  end

  defp render_single_attr(_key, nil, _sanitize_urls?, _opts), do: []
  defp render_single_attr(_key, false, _sanitize_urls?, _opts), do: []

  defp render_single_attr(key, raw_v, sanitize_urls?, opts) do
    if not Sanitizer.valid_attr_name?(key) or Sanitizer.dangerous_attr?(key, opts) do
      []
    else
      case safe_attr_value(raw_v) do
        {:ok, val_str} -> emit_sanitized_attr(key, val_str, sanitize_urls?, opts)
        :error -> []
      end
    end
  end

  defp safe_attr_key(k) when is_binary(k), do: {:ok, k}
  defp safe_attr_key(k) when is_atom(k) and not is_nil(k), do: {:ok, Atom.to_string(k)}
  defp safe_attr_key(_), do: :error

  defp safe_attr_value(true), do: {:ok, ""}
  defp safe_attr_value(v) when is_binary(v), do: {:ok, v}
  defp safe_attr_value(v) when is_integer(v), do: {:ok, Integer.to_string(v)}
  defp safe_attr_value(v) when is_float(v), do: {:ok, Float.to_string(v)}
  defp safe_attr_value(v) when is_atom(v), do: {:ok, Atom.to_string(v)}
  defp safe_attr_value(v) when is_list(v), do: :error

  defp safe_attr_value(v) when is_struct(v) do
    case String.Chars.impl_for(v) do
      nil -> :error
      _impl -> {:ok, to_string(v)}
    end
  rescue
    _ -> :error
  end

  defp safe_attr_value(_), do: :error

  defp emit_sanitized_attr(key, val_str, true, opts) do
    if Sanitizer.url_attr?(key) do
      url_opts = Keyword.take(opts, [:allowed_schemes, :allow_data_images])

      case Sanitizer.sanitize_url(val_str, url_opts) do
        nil -> []
        safe_url -> [" ", key, "=\"", Sanitizer.escape_html_iodata(safe_url), "\""]
      end
    else
      [" ", key, "=\"", Sanitizer.escape_html_iodata(val_str), "\""]
    end
  end

  defp emit_sanitized_attr(key, val_str, false, _opts) do
    [" ", key, "=\"", Sanitizer.escape_html_iodata(val_str), "\""]
  end

  defp check_suspicious_array!(spec, attrs) when is_list(spec) and is_map(attrs) do
    Enum.each(attrs, fn {_k, v} ->
      if is_list(v) and v == spec do
        raise ArgumentError, "Array returned by toDOM matches a node attribute value"
      end
    end)
  end

  defp check_suspicious_array!(_spec, _attrs), do: :ok
end
