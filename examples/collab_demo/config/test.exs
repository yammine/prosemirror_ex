import Config

config :collab_demo, CollabDemoWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: String.duplicate("t", 64),
  server: false,
  pubsub_server: CollabDemo.PubSub

config :logger, level: :warning
config :phoenix, :plug_init_mode, :runtime
