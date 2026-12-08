defmodule ProsemirrorEx.Transform.StepTest.OverrideStep do
  @behaviour ProsemirrorEx.Transform.Step
  alias ProsemirrorEx.Transform.{StepMap, StepResult}

  defstruct []

  @impl true
  def apply(_step, _doc), do: StepResult.fail("noop")
  @impl true
  def invert(step, _doc), do: step
  @impl true
  def step_map(_step), do: StepMap.empty()
  @impl true
  def to_json(_step), do: %{}
  @impl true
  def merge(_step, _other), do: nil
  @impl true
  def map(_step, _mapping), do: nil
  @impl true
  def from_json(_schema, _json), do: %__MODULE__{}
end

defmodule ProsemirrorEx.Transform.StepTest.ConcurrentStep do
  @behaviour ProsemirrorEx.Transform.Step
  alias ProsemirrorEx.Transform.{StepMap, StepResult}

  defstruct [:id]

  @impl true
  def apply(_step, _doc), do: StepResult.fail("noop")
  @impl true
  def invert(step, _doc), do: step
  @impl true
  def step_map(_step), do: StepMap.empty()
  @impl true
  def to_json(step), do: %{"stepType" => step.id}
  @impl true
  def merge(_step, _other), do: nil
  @impl true
  def map(_step, _mapping), do: nil
  @impl true
  def from_json(_schema, json), do: %__MODULE__{id: json["stepType"]}
end

defmodule ProsemirrorEx.Transform.StepTest.FakeStep do
  @behaviour ProsemirrorEx.Transform.Step
  alias ProsemirrorEx.Transform.{StepMap, StepResult}

  @impl true
  def apply(_step, _doc), do: StepResult.fail("not implemented")
  @impl true
  def invert(_step, _doc), do: nil
  @impl true
  def step_map(_step), do: StepMap.empty()
  @impl true
  def to_json(_step), do: %{}
  @impl true
  def merge(_step, _other), do: nil
  @impl true
  def map(_step, _mapping), do: nil
  @impl true
  def from_json(_schema, _json), do: %{}
end

defmodule ProsemirrorEx.Transform.StepTest.MinimalUsingStep do
  use ProsemirrorEx.Transform.Step
  alias ProsemirrorEx.Transform.StepResult

  defstruct [:label]

  def apply(_step, doc), do: StepResult.ok(doc)
  def invert(step, _doc), do: step
  def to_json(step), do: %{"stepType" => "minimal_using", "label" => step.label}
  def map(step, _mapping), do: step
  def from_json(_schema, json), do: %__MODULE__{label: json["label"]}
end

defmodule ProsemirrorEx.Transform.StepTest.OverridingUsingStep do
  use ProsemirrorEx.Transform.Step
  alias ProsemirrorEx.Transform.{StepMap, StepResult}

  defstruct [:val]

  @impl true
  def apply(_step, doc), do: StepResult.ok(doc)
  @impl true
  def invert(step, _doc), do: step
  @impl true
  def step_map(_step), do: StepMap.new([0, 0, 1])
  @impl true
  def to_json(step), do: %{"stepType" => "overriding_using", "val" => step.val}
  @impl true
  def merge(%__MODULE__{val: a}, %__MODULE__{val: b}), do: %__MODULE__{val: a + b}
  @impl true
  def map(step, _mapping), do: step
  @impl true
  def from_json(_schema, json), do: %__MODULE__{val: json["val"]}
end

defmodule ProsemirrorEx.Transform.StepTest do
  use ExUnit.Case, async: true

  import ProsemirrorEx.TestHelpers

  alias ProsemirrorEx.Transform.{Step, StepMap, StepResult, TransformError}

  alias ProsemirrorEx.Transform.StepTest.{
    ConcurrentStep,
    FakeStep,
    MinimalUsingStep,
    OverrideStep,
    OverridingUsingStep
  }

  describe "TransformError" do
    test "is an exception with a message" do
      error = %TransformError{message: "something went wrong"}
      assert error.message == "something went wrong"
    end

    test "can be raised" do
      assert_raise TransformError, "test error", fn ->
        raise TransformError, "test error"
      end
    end
  end

  describe "StepResult" do
    test "ok/1 creates a successful result" do
      result = StepResult.ok(:fake_doc)
      assert result.doc == :fake_doc
      assert result.failed == nil
    end

    test "fail/1 creates a failed result" do
      result = StepResult.fail("something went wrong")
      assert result.doc == nil
      assert result.failed == "something went wrong"
    end

    test "from_replace/4 returns ok on successful replace" do
      {doc_node, _tags} = doc([p(["hello"])])
      slice = ProsemirrorEx.Model.Slice.empty()
      result = StepResult.from_replace(doc_node, 1, 1, slice)
      assert result.doc != nil
      assert result.failed == nil
    end

    test "from_replace/4 returns fail on invalid replace" do
      {doc_node, _tags} = doc([p(["hello"])])
      # Create a slice that can't be validly inserted (open depth too deep)
      # Use an invalid replacement that will trigger a ReplaceError
      {inner_doc, _} = doc([p(["nested"])])

      bad_slice = %ProsemirrorEx.Model.Slice{
        content: inner_doc.content,
        open_start: 5,
        open_end: 5
      }

      result = StepResult.from_replace(doc_node, 1, 1, bad_slice)
      assert result.failed != nil
      assert result.doc == nil
    end

    test "from_replace/4 returns fail on out-of-bounds positions" do
      {doc_node, _tags} = doc([p(["hello"])])
      slice = ProsemirrorEx.Model.Slice.empty()

      assert %StepResult{doc: nil, failed: msg1} = StepResult.from_replace(doc_node, -1, 2, slice)
      assert is_binary(msg1)

      assert %StepResult{doc: nil, failed: msg2} =
               StepResult.from_replace(doc_node, 0, 999, slice)

      assert is_binary(msg2)

      assert %StepResult{doc: nil, failed: msg3} = StepResult.from_replace(doc_node, 4, 2, slice)
      assert is_binary(msg3)
    end
  end

  describe "Step behaviour" do
    test "Step module defines the expected callbacks" do
      # Verify the behaviour callbacks are defined
      callbacks = ProsemirrorEx.Transform.Step.behaviour_info(:callbacks)
      callback_names = Enum.map(callbacks, fn {name, _arity} -> name end)

      assert :apply in callback_names
      assert :invert in callback_names
      assert :step_map in callback_names
      assert :to_json in callback_names
      assert :merge in callback_names
      assert :map in callback_names
      assert :from_json in callback_names
    end

    test "Step dispatch wrappers delegate to step struct module" do
      {doc_node, _} = doc([p(["hello"])])
      schema = test_schema()
      text = ProsemirrorEx.Model.Schema.text(schema, "a")
      slice = ProsemirrorEx.Model.Slice.new(ProsemirrorEx.Model.Fragment.from(text), 0, 0)
      step1 = ProsemirrorEx.Transform.ReplaceStep.new(6, 6, slice)
      step2 = ProsemirrorEx.Transform.ReplaceStep.new(7, 7, slice)

      res = Step.apply(step1, doc_node)
      assert res.failed == nil

      inv = Step.invert(step1, doc_node)
      assert Step.apply(inv, res.doc).doc |> ProsemirrorEx.Model.Node.eq(doc_node)

      assert Step.step_map(step1) == ProsemirrorEx.Transform.StepMap.new([6, 0, 1])
      assert Step.to_json(step1)["stepType"] == "replace"
      assert Step.merge(step1, step2) != nil

      mapped = Step.map(step1, ProsemirrorEx.Transform.StepMap.offset(2))
      assert mapped.from == 8
    end
  end

  describe "Step registry" do
    test "built-in steps dispatch directly via from_json/2, decode/2, and decode!/2" do
      schema = test_schema()
      json = %{"stepType" => "replace", "from" => 1, "to" => 2}

      step = Step.from_json(schema, json)
      assert step.__struct__ == ProsemirrorEx.Transform.ReplaceStep
      assert {:ok, ^step} = Step.decode(schema, json)
      assert ^step = Step.decode!(schema, json)

      assert_raise ArgumentError, ~r/Invalid input/, fn ->
        Step.decode!(schema, %{})
      end
    end

    test "unregister_json_id/1 removes registered IDs idempotently and allows re-registration" do
      id = "unregister_step_#{System.unique_integer([:positive])}"

      assert :ok == Step.unregister_json_id(id)
      assert ConcurrentStep == Step.json_id(id, ConcurrentStep)
      assert %ConcurrentStep{id: ^id} = Step.from_json(nil, %{"stepType" => id})

      assert :ok == Step.unregister_json_id(id)
      assert :ok == Step.unregister_json_id(id)

      assert_raise ArgumentError, ~r/No step type/, fn ->
        Step.from_json(nil, %{"stepType" => id})
      end

      assert FakeStep == Step.json_id(id, FakeStep)
      assert Step.from_json(nil, %{"stepType" => id}) == %{}
      assert :ok == Step.unregister_json_id(id)
    end

    test "json_id/2 rejects overriding built-in step IDs" do
      for builtin <-
            ~w(replace replaceAround addMark removeMark addNodeMark removeNodeMark attr docAttr) do
        assert_raise ArgumentError, ~r/Duplicate use of step JSON ID/, fn ->
          Step.json_id(builtin, OverrideStep)
        end
      end
    end

    test "concurrent json_id/2 registrations preserve all distinct IDs" do
      prefix = "concurrent_step_#{System.unique_integer([:positive])}_"

      1..20
      |> Task.async_stream(
        fn i ->
          id = prefix <> Integer.to_string(i)
          Step.json_id(id, ConcurrentStep)
          id
        end,
        max_concurrency: 10
      )
      |> Enum.each(fn {:ok, id} ->
        assert %ConcurrentStep{id: ^id} = Step.from_json(nil, %{"stepType" => id})
      end)
    end

    test "json_id/2 registers a step module" do
      Step.json_id("fake_step_test", FakeStep)
      assert Step.from_json(nil, %{"stepType" => "fake_step_test"}) == %{}
    end

    test "from_json/2 raises for missing stepType" do
      assert_raise ArgumentError, ~r/Invalid input/, fn ->
        Step.from_json(nil, %{})
      end
    end

    test "from_json/2 raises for unknown stepType" do
      assert_raise ArgumentError, ~r/No step type/, fn ->
        Step.from_json(nil, %{"stepType" => "nonexistent_step_type_xyz"})
      end
    end

    test "json_id/2 raises for duplicate ID" do
      Step.json_id("duplicate_test_id", FakeStep)

      assert_raise ArgumentError, ~r/Duplicate use of step JSON ID/, fn ->
        Step.json_id("duplicate_test_id", FakeStep)
      end
    end

    test "concurrent duplicate json_id/2 registrations allow exactly one winner" do
      dup_id = "race_dup_step_#{System.unique_integer([:positive])}"

      results =
        1..10
        |> Task.async_stream(
          fn _ ->
            try do
              {:ok, Step.json_id(dup_id, ConcurrentStep)}
            rescue
              ArgumentError -> :duplicate
            end
          end,
          max_concurrency: 10
        )
        |> Enum.map(fn {:ok, res} -> res end)

      assert Enum.count(results, &(&1 == {:ok, ConcurrentStep})) == 1
      assert Enum.count(results, &(&1 == :duplicate)) == 9
    end

    test "from_json/3 and decode/3 support stateless :custom_steps without global registration" do
      schema = test_schema()
      unregistered_id = "stateless_custom_#{System.unique_integer([:positive])}"
      json = %{"stepType" => unregistered_id, "label" => "hi"}

      # Not globally registered
      assert {:error, _} = Step.decode(schema, json)

      assert_raise ArgumentError, ~r/No step type/, fn ->
        Step.from_json(schema, json)
      end

      # Stateless decoding via :custom_steps option
      opts = [custom_steps: %{unregistered_id => MinimalUsingStep}]
      assert %MinimalUsingStep{label: "hi"} = Step.from_json(schema, json, opts)
      assert %MinimalUsingStep{label: "hi"} = Step.decode!(schema, json, opts)
      assert {:ok, %MinimalUsingStep{label: "hi"}} = Step.decode(schema, json, opts)

      # Dropped :step_types synonym is rejected as an unknown key
      assert {:error, step_types_err} =
               Step.decode(schema, json, step_types: %{unregistered_id => MinimalUsingStep})

      assert step_types_err =~ "unknown keys"

      # Built-in step types cannot be shadowed by :custom_steps
      builtin_json = %{"stepType" => "replace", "from" => 1, "to" => 2}

      assert {:ok, %ProsemirrorEx.Transform.ReplaceStep{}} =
               Step.decode(schema, builtin_json, custom_steps: %{"replace" => OverrideStep})

      # Still remains unregistered globally
      assert {:error, _} = Step.decode(schema, json)

      # Invalid :custom_steps option returns clean error from decode/3
      assert {:error, _} = Step.decode(schema, json, custom_steps: :not_a_map)
      assert {:error, _} = Step.decode(schema, json, custom_steps: %{unregistered_id => "bad"})
      assert {:error, _} = Step.decode(schema, json, custom_steps: %{unregistered_id => nil})
      assert {:error, _} = Step.decode(schema, json, custom_steps: %{unregistered_id => true})

      # Unknown option keys raise ArgumentError in from_json/3 and return error in decode/3
      assert_raise ArgumentError, ~r/unknown keys/, fn ->
        Step.from_json(schema, builtin_json, custom_step: %{})
      end

      assert {:error, msg} = Step.decode(schema, builtin_json, custom_step: %{})
      assert msg =~ "unknown keys"
    end

    test "ETS registry owner lives in OTP stdlib (:timer) and survives short-lived caller exit" do
      id = "stdlib_owner_step_#{System.unique_integer([:positive])}"

      task =
        Task.async(fn ->
          Step.json_id(id, ConcurrentStep)
        end)

      assert ConcurrentStep == Task.await(task)

      # Wait briefly for task exit to complete
      ref = Process.monitor(task.pid)

      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        200 -> :ok
      end

      assert %ConcurrentStep{id: ^id} = Step.from_json(nil, %{"stepType" => id})

      table = :ets.whereis(:prosemirror_ex_step_registry)
      assert table != :undefined
      owner = :ets.info(table, :owner)
      assert is_pid(owner)
      assert Process.alive?(owner)
      assert Process.whereis(:prosemirror_ex_step_registry_owner) == owner

      assert {:registered_name, :prosemirror_ex_step_registry_owner} =
               Process.info(owner, :registered_name)

      # Owner must be parked in OTP stdlib (:timer), never running Step code
      assert {:current_function, {:timer, :sleep, 1}} = Process.info(owner, :current_function)
      assert {:initial_call, {:timer, :sleep, 1}} = Process.info(owner, :initial_call)
    end

    test "json_id/2 rejects nil and boolean modules without poisoning the ID" do
      id = "unpoisoned_step_#{System.unique_integer([:positive])}"

      for bad_module <- [nil, true, false, "NotAModule", 123] do
        assert_raise ArgumentError, ~r/Invalid step module/, fn ->
          Step.json_id(id, bad_module)
        end
      end

      # ID must not be poisoned; valid registration afterwards succeeds
      assert FakeStep == Step.json_id(id, FakeStep)
      assert Step.from_json(nil, %{"stepType" => id}) == %{}
    end
  end

  describe "use ProsemirrorEx.Transform.Step (R3.4)" do
    test "provides default step_map/1 and merge/2 and supports overriding" do
      {doc_node, _} = doc([p(["hello"])])
      s1 = %MinimalUsingStep{label: "a"}
      s2 = %MinimalUsingStep{label: "b"}

      assert Step.step_map(s1) == StepMap.empty()
      assert Step.merge(s1, s2) == nil
      assert Step.apply(s1, doc_node).doc == doc_node

      o1 = %OverridingUsingStep{val: 2}
      o2 = %OverridingUsingStep{val: 3}
      assert Step.step_map(o1) == StepMap.new([0, 0, 1])
      assert Step.merge(o1, o2) == %OverridingUsingStep{val: 5}
    end
  end
end
