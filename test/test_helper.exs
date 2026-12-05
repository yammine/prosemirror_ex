ProsemirrorEx.Transform.StepRegistry.ensure_registered()

conformance_node_modules = Path.expand("conformance/node_modules", __DIR__)
node_bin = System.find_executable("node")
conformance_ready? = node_bin != nil and File.dir?(conformance_node_modules)
require_conformance? = System.get_env("PROSEMIRROR_CONFORMANCE") in ["1", "true"]

if not conformance_ready? and not require_conformance? do
  IO.warn(
    "Node.js conformance dependencies not ready (node=#{inspect(node_bin)}, " <>
      "node_modules=#{conformance_node_modules}); excluding :conformance tests. " <>
      "Run `npm --prefix test/conformance ci` to enable."
  )

  ExUnit.configure(exclude: [:conformance])
end

if Code.ensure_loaded?(:telemetry) do
  {:ok, _} = Application.ensure_all_started(:telemetry)
end

ExUnit.start()
