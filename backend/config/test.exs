import Config

# Sentry.Test uses a local Bypass collector; the explicit nil DSN ensures
# the test suite never inherits a real Sentry destination from the shell.
config :sentry,
  dsn: nil,
  traces_sample_rate: 0.0,
  test_mode: true

# Configure SQLite for test environment
config :backend, Backend.Repo,
  adapter: Ecto.Adapters.SQLite3,
  database: Path.expand("../priv/pacemate_test.db", __DIR__),
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 10

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :backend, BackendWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "ia+Ju7CZL+Ix8/QpUMPnJq3BLsyuIDSu2iqng1b+EvDfxZYDvdAmqHoJGeSBldC9",
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true
