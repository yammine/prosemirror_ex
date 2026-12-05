# E2E Test Helper Marker
#
# When running `mix test e2e_test` from the project root, Mix automatically
# loads `test/test_helper.exs` (which runs `StepRegistry.ensure_registered/0`
# and `ExUnit.start/0`) and ignores `*_helper.exs` files in test discovery.
#
# Each `e2e_test/*_test.exs` file loads the shared opaque-box helper module
# directly via:
#
#     Code.require_file("e2e_helper.exs", __DIR__)
#
# This keeps `e2e_test/` completely decoupled from `test/support/test_helpers.ex`
# and ensures in-flight `mix test` runs against `test/` never break on
# unimplemented v0.5.0 modules.
