defmodule ProsemirrorEx.Schema.OrderedMapTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ProsemirrorEx.Model.{Mark, Node, Schema}
  alias ProsemirrorEx.Schema.{Basic, List, OrderedMap}

  describe "constructors and conversions" do
    test "new/0 returns an empty OrderedMap" do
      om = OrderedMap.new()
      assert om == %OrderedMap{entries: []}
      assert OrderedMap.size(om) == 0
      assert OrderedMap.to_list(om) == []
      assert OrderedMap.to_map(om) == %{}
      assert OrderedMap.keys(om) == []
      assert OrderedMap.values(om) == []
    end

    test "new/1 and from/1 accept nil, tuple list, plain map, and OrderedMap" do
      assert OrderedMap.from(nil) == OrderedMap.new()
      assert OrderedMap.new([]) == OrderedMap.new()

      from_list = OrderedMap.from([{"a", 1}, {"b", 2}])
      assert OrderedMap.to_list(from_list) == [{"a", 1}, {"b", 2}]
      assert OrderedMap.from(from_list) == from_list

      from_map = OrderedMap.from(%{"x" => 10})
      assert OrderedMap.get(from_map, "x") == 10
      assert OrderedMap.size(from_map) == 1
    end

    test "from/1 deduplicates duplicate keys keeping first-seen position and latest value" do
      om = OrderedMap.from([{"a", 1}, {"b", 2}, {"a", 3}, {"c", 4}, {"b", 5}])
      assert OrderedMap.to_list(om) == [{"a", 3}, {"b", 5}, {"c", 4}]
      assert OrderedMap.keys(om) == ["a", "b", "c"]
      assert OrderedMap.values(om) == [3, 5, 4]
    end

    test "from/1 raises ArgumentError on invalid input or non-2-tuple entries" do
      assert_raise ArgumentError, fn -> OrderedMap.from("invalid") end
      assert_raise ArgumentError, fn -> OrderedMap.from([:not_a_tuple]) end
      assert_raise ArgumentError, fn -> OrderedMap.from([{"a", 1, 2}]) end
    end
  end

  describe "get, has_key?, and Access / Enumerable protocols" do
    test "get/2, get/3, and has_key?/2 handle present, nil-valued, and missing keys" do
      om = OrderedMap.from([{"a", 1}, {"nil_val", nil}])

      assert OrderedMap.get(om, "a") == 1
      assert OrderedMap.get(om, "nil_val") == nil
      assert OrderedMap.get(om, "nil_val", :fallback) == nil
      assert OrderedMap.get(om, "missing") == nil
      assert OrderedMap.get(om, "missing", :fallback) == :fallback

      assert OrderedMap.has_key?(om, "a")
      assert OrderedMap.has_key?(om, "nil_val")
      refute OrderedMap.has_key?(om, "missing")
    end

    test "Access behaviour supports bracket lookup, Access.fetch/2, get_and_update/3, and pop/2" do
      om = OrderedMap.from([{"first", 1}, {"second", 2}])

      assert om["first"] == 1
      assert om["missing"] == nil
      assert Access.fetch(om, "second") == {:ok, 2}
      assert Access.fetch(om, "missing") == :error

      {old, updated} =
        Access.get_and_update(om, "first", fn v -> {v, v + 10} end)

      assert old == 1
      assert OrderedMap.to_list(updated) == [{"first", 11}, {"second", 2}]

      {popped, after_pop} = Access.pop(om, "first")
      assert popped == 1
      assert OrderedMap.to_list(after_pop) == [{"second", 2}]

      {nil, unchanged} = Access.pop(om, "missing")
      assert unchanged == om

      {_old, popped_via_update} = Access.get_and_update(om, "second", fn _ -> :pop end)
      assert OrderedMap.to_list(popped_via_update) == [{"first", 1}]
    end

    test "Enumerable yields {key, value} pairs in order and works directly with Schema.new/1" do
      om = OrderedMap.from([{"a", 1}, {"b", 2}, {"c", 3}])

      assert Enum.to_list(om) == [{"a", 1}, {"b", 2}, {"c", 3}]
      assert Enum.count(om) == 3
      assert Enum.map(om, fn {k, v} -> "#{k}=#{v}" end) == ["a=1", "b=2", "c=3"]
      assert Enum.member?(om, {"b", 2})
      refute Enum.member?(om, {"b", 99})

      nodes_om = OrderedMap.from(Basic.nodes())
      marks_om = OrderedMap.from(Basic.marks())
      schema = Schema.new(%{"nodes" => nodes_om, "marks" => marks_om})
      assert Map.has_key?(schema.nodes, "paragraph")
      assert Map.has_key?(schema.marks, "em")
    end

    test "for_each/2 invokes callback in order and returns :ok" do
      om = OrderedMap.from([{"x", 1}, {"y", 2}])
      parent = self()

      assert :ok == OrderedMap.for_each(om, fn k, v -> send(parent, {:seen, k, v}) end)
      assert_received {:seen, "x", 1}
      assert_received {:seen, "y", 2}
    end

    test "Collectable protocol collects {key, value} pairs preserving order and deduplicating" do
      collected =
        for {k, v} <- [{"a", 1}, {"b", 2}, {"a", 10}, {"c", 3}], into: OrderedMap.new() do
          {k, v}
        end

      assert OrderedMap.to_list(collected) == [{"a", 10}, {"b", 2}, {"c", 3}]

      merged = Enum.into([{"b", 20}, {"d", 4}], collected)
      assert OrderedMap.to_list(merged) == [{"a", 10}, {"b", 20}, {"c", 3}, {"d", 4}]

      assert_raise ArgumentError, ~r/Expected \{key, value\} tuple/, fn ->
        Enum.into([:invalid_entry], OrderedMap.new())
      end
    end

    test "Inspect protocol renders compact ordered entries" do
      assert inspect(OrderedMap.new()) == "#ProsemirrorEx.Schema.OrderedMap<[]>"

      om = OrderedMap.from([{"a", 1}, {"b", 2}])
      assert inspect(om) == ~s(#ProsemirrorEx.Schema.OrderedMap<[{"a", 1}, {"b", 2}]>)
    end
  end

  describe "update, put, remove, and positional insertions" do
    test "update/3 replaces existing key in place and appends missing key at end" do
      om = OrderedMap.from([{"a", 1}, {"b", 2}, {"c", 3}])

      replaced = OrderedMap.update(om, "b", 20)
      assert OrderedMap.to_list(replaced) == [{"a", 1}, {"b", 20}, {"c", 3}]

      appended = OrderedMap.update(replaced, "d", 40)
      assert OrderedMap.to_list(appended) == [{"a", 1}, {"b", 20}, {"c", 3}, {"d", 40}]

      assert OrderedMap.put(om, "b", 99) == OrderedMap.update(om, "b", 99)
    end

    test "update/4 renames key in place and deduplicates when new_key already exists" do
      om = OrderedMap.from([{"a", 1}, {"b", 2}, {"c", 3}])

      renamed = OrderedMap.update(om, "b", 20, "b2")
      assert OrderedMap.to_list(renamed) == [{"a", 1}, {"b2", 20}, {"c", 3}]

      collision = OrderedMap.update(om, "a", 10, "c")
      assert OrderedMap.to_list(collision) == [{"c", 10}, {"b", 2}]

      missing_rename = OrderedMap.update(om, "missing", 9, "new_name")
      assert OrderedMap.to_list(missing_rename) == [{"a", 1}, {"b", 2}, {"c", 3}, {"new_name", 9}]
    end

    test "remove/2 deletes present key and returns unchanged OrderedMap when absent" do
      om = OrderedMap.from([{"a", 1}, {"b", 2}])
      assert OrderedMap.to_list(OrderedMap.remove(om, "a")) == [{"b", 2}]
      assert OrderedMap.remove(om, "missing") == om
    end

    test "add_to_start/3 and add_to_end/3 insert or move keys without duplication" do
      om = OrderedMap.from([{"a", 1}, {"b", 2}, {"c", 3}])

      assert OrderedMap.to_list(OrderedMap.add_to_start(om, "z", 0)) == [
               {"z", 0},
               {"a", 1},
               {"b", 2},
               {"c", 3}
             ]

      assert OrderedMap.to_list(OrderedMap.add_to_start(om, "c", 30)) == [
               {"c", 30},
               {"a", 1},
               {"b", 2}
             ]

      assert OrderedMap.to_list(OrderedMap.add_to_end(om, "a", 10)) == [
               {"b", 2},
               {"c", 3},
               {"a", 10}
             ]
    end

    test "add_before/4 and add_after/4 handle boundaries, moves, and missing targets" do
      om = OrderedMap.from([{"a", 1}, {"b", 2}, {"c", 3}])

      assert OrderedMap.to_list(OrderedMap.add_before(om, "a", "head", 0)) == [
               {"head", 0},
               {"a", 1},
               {"b", 2},
               {"c", 3}
             ]

      assert OrderedMap.to_list(OrderedMap.add_after(om, "c", "tail", 4)) == [
               {"a", 1},
               {"b", 2},
               {"c", 3},
               {"tail", 4}
             ]

      # Moving an existing key relocates without duplicating
      assert OrderedMap.to_list(OrderedMap.add_before(om, "b", "c", 30)) == [
               {"a", 1},
               {"c", 30},
               {"b", 2}
             ]

      assert OrderedMap.to_list(OrderedMap.add_after(om, "b", "a", 10)) == [
               {"b", 2},
               {"a", 10},
               {"c", 3}
             ]

      # Missing target appends at end
      assert OrderedMap.to_list(OrderedMap.add_before(om, "missing", "x", 9)) == [
               {"a", 1},
               {"b", 2},
               {"c", 3},
               {"x", 9}
             ]

      assert OrderedMap.to_list(OrderedMap.add_after(om, "missing", "x", 9)) == [
               {"a", 1},
               {"b", 2},
               {"c", 3},
               {"x", 9}
             ]
    end

    test "prepend/2, append/2, and subtract/2 handle lists, maps, OrderedMaps, and overrides" do
      om = OrderedMap.from([{"a", 1}, {"b", 2}, {"c", 3}])

      prepended = OrderedMap.prepend(om, [{"c", 30}, {"z", 0}])
      assert OrderedMap.to_list(prepended) == [{"c", 30}, {"z", 0}, {"a", 1}, {"b", 2}]

      appended = OrderedMap.append(om, OrderedMap.from([{"a", 10}, {"d", 4}]))
      assert OrderedMap.to_list(appended) == [{"b", 2}, {"c", 3}, {"a", 10}, {"d", 4}]

      subtracted = OrderedMap.subtract(om, [{"b", :ignored}, {"missing", :ignored}])
      assert OrderedMap.to_list(subtracted) == [{"a", 1}, {"c", 3}]

      assert OrderedMap.prepend(om, []) == om
      assert OrderedMap.append(om, nil) == om
      assert OrderedMap.subtract(om, %{}) == om
    end
  end

  describe "ProseMirror Schema composition" do
    test "composes Basic + List + custom node/mark preserving mark ranks" do
      highlight = %{"attrs" => %{"color" => %{"default" => "yellow", "validate" => "string"}}}

      marks_om =
        Basic.marks()
        |> OrderedMap.from()
        |> OrderedMap.add_before("code", "highlight", highlight)
        |> OrderedMap.remove("em")
        |> OrderedMap.prepend([{"em", %{}}])

      nodes =
        Basic.nodes()
        |> OrderedMap.from()
        |> OrderedMap.to_list()
        |> List.add_list_nodes("paragraph block*", "block")

      schema = Schema.new(%{"nodes" => nodes, "marks" => marks_om})

      assert schema.marks["em"].rank == 0
      assert schema.marks["highlight"].rank < schema.marks["code"].rank

      doc =
        Schema.node(schema, "doc", nil, [
          Schema.node(schema, "bullet_list", nil, [
            Schema.node(schema, "list_item", nil, [
              Schema.node(schema, "paragraph", nil, [
                Schema.text(schema, "hi", [
                  Schema.mark(schema, "highlight", %{"color" => "cyan"}),
                  Schema.mark(schema, "em")
                ])
              ])
            ])
          ])
        ])

      assert Node.check(doc) == :ok
      p = doc |> Node.child(0) |> Node.child(0) |> Node.child(0)
      assert Enum.map(Node.child(p, 0).marks, & &1.type.name) == ["em", "highlight"]
      assert Mark.set_from(Node.child(p, 0).marks) == Node.child(p, 0).marks
    end
  end

  describe "properties" do
    property "OrderedMap keys are always unique across arbitrary sequences of operations" do
      key_gen = member_of(["a", "b", "c", "d", "e"])

      op_gen =
        one_of([
          tuple({constant(:update), key_gen, integer()}),
          tuple({constant(:remove), key_gen}),
          tuple({constant(:add_to_start), key_gen, integer()}),
          tuple({constant(:add_to_end), key_gen, integer()}),
          tuple({constant(:add_before), key_gen, key_gen, integer()}),
          tuple({constant(:add_after), key_gen, key_gen, integer()})
        ])

      check all(ops <- list_of(op_gen, max_length: 25)) do
        om =
          Enum.reduce(ops, OrderedMap.new(), fn
            {:update, k, v}, acc -> OrderedMap.update(acc, k, v)
            {:remove, k}, acc -> OrderedMap.remove(acc, k)
            {:add_to_start, k, v}, acc -> OrderedMap.add_to_start(acc, k, v)
            {:add_to_end, k, v}, acc -> OrderedMap.add_to_end(acc, k, v)
            {:add_before, p, k, v}, acc -> OrderedMap.add_before(acc, p, k, v)
            {:add_after, p, k, v}, acc -> OrderedMap.add_after(acc, p, k, v)
          end)

        keys = OrderedMap.keys(om)
        assert Enum.uniq(keys) == keys
        assert OrderedMap.size(om) == length(keys)
        assert OrderedMap.to_map(om) == Map.new(OrderedMap.to_list(om))
      end
    end
  end
end
