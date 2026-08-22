# Nomad client agent 3 — compute node.
#
# Identical in role to client-2. Two interchangeable compute nodes are what
# make the failure demo meaningful: killing a worker on one node has somewhere
# real to reschedule to, and `spread` across two nodes is observable.
#
# See client-1.hcl for why data_dir, ports and the dynamic port range must be
# unique per co-located client.

name       = "client-3"
region     = "global"
datacenter = "dc1"
data_dir   = "/opt/nomad/data/client-3"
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
  # each claim the whole machine. Identical to client-2 so the two compute
  # nodes stay genuinely interchangeable.
  cpu_total_compute = 4000
  memory_total_mb   = 1950

  min_dynamic_port = 24000
  max_dynamic_port = 25999

  cgroup_parent = "/nomad-client-3"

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
  http = 5666
  rpc  = 5667
}

telemetry {
  collection_interval        = "5s"
  disable_hostname           = true
  prometheus_metrics         = true
  publish_allocation_metrics = true
  publish_node_metrics       = true
}
