# Nomad client agent 2 — compute node.
#
# Stateless workload only: batch API, batch workers, fraud consumers. It
# does not declare pgdata or redisdata, so the scheduler physically cannot
# place PostgreSQL or Redis here. replaydata is the exception — a read-only
# copy of the producer input, shared because all four agents share one VM
# filesystem.
#
# See client-1.hcl for why data_dir, ports and the dynamic port range must be
# unique per co-located client.

name       = "client-2"
region     = "global"
datacenter = "dc1"
data_dir   = "/opt/nomad/data/client-2"
bind_addr  = "0.0.0.0"
log_level  = "INFO"

server {
  enabled = false
}

client {
  enabled = true
  servers = ["127.0.0.1:4647"]

  node_class = "compute"

  meta {
    role    = "compute"
    storage = "false"
    ingress = "false"
  }

  # See client-1.hcl for why these are declared rather than fingerprinted:
  # arm64 reports cpu.totalcompute = 0, and three clients sharing one VM would
  # each claim the whole machine. Identical to client-3 so the two compute
  # nodes stay genuinely interchangeable.
  cpu_total_compute = 4000
  memory_total_mb   = 1950

  min_dynamic_port = 22000
  max_dynamic_port = 23999

  cgroup_parent = "/nomad-client-2"

  reserved {
    reserved_ports = "22,4646-4648,5646-5647,5656-5657,5666-5667"
  }
  # Replay dataset for the fraud producer. Read-only: the producer only reads
  # it, and marking it so means a bug cannot corrupt the source data.
  #
  # Declared on every client rather than only the data node. All four agents
  # share one VM filesystem here, so the compute nodes can read the same path;
  # on separate machines this would have to be object storage instead.
  host_volume "replaydata" {
    path      = "/opt/nomad/volumes/replaydata"
    read_only = true
  }
}

ports {
  http = 5656
  rpc  = 5657
}

telemetry {
  collection_interval        = "5s"
  disable_hostname           = true
  prometheus_metrics         = true
  publish_allocation_metrics = true
  publish_node_metrics       = true
}
