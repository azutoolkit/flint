require "azu/dev"
require "./dev/panel"
require "./dev/telemetry"

# Opt-in, for an Azu app in development: `require "flint/dev"` after `require "azu/dev"` adds the tab Deployments to
# `/dev-dashboard` and sends the same to `azu dev`. Everything comes from the `flint` program, and every button runs it,
# so the tab has the locks and checks of the command line.
Azu::Dev.panel("deployments", "Deployments", "What was deployed from this directory with Flint, and what to do about it", icon: "send") do
  Flint::Dev::DeploymentsPanel.new
end

Azu::Instrumentation.on_prepare { |config| Flint::Dev::Telemetry.start if config.env.development? }
