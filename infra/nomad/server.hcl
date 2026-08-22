# Nomad server agent.
#
# One server, no raft quorum. This is a deliberate single point of failure for
# a local exercise: losing it loses scheduling and the variables store, and
# that cost is recorded in ADR-002 rather than hidden.
#
# The server runs with `client { enabled = false }` so that it only schedules.
# Keeping workload off the server means a placement decision is always a real
# decision between the three clients.

name       = "server-1"
region     = "global"
datacenter = "dc1"
data_dir   = "/opt/nomad/data/server"
bind_addr  = "0.0.0.0"
log_level  = "INFO"

server {
  enabled = true

  # A single server bootstraps its own raft peer set. Any other value here
  # leaves the cluster waiting forever for peers that will never arrive.
  bootstrap_expect = 1
}

client {
  enabled = false
}

# Default Nomad ports. The clients deliberately do not use these, because all
# four agents share one host and therefore one network namespace.
ports {
  http = 4646
  rpc  = 4647
  serf = 4648
}

# Native service discovery is the choice recorded in ADR-003; no Consul block
# appears anywhere in this repository.

telemetry {
  collection_interval        = "5s"
  disable_hostname           = true
  prometheus_metrics         = true
  publish_allocation_metrics = true
  publish_node_metrics       = true
}
