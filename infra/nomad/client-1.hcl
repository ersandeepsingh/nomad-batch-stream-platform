# Nomad client agent 1 — the data node.
#
# This is the only node that owns storage. PostgreSQL and Redis are pinned
# here by constraint because their static host volumes exist here and nowhere
# else, which is what makes the placement constraint mean something rather
# than being decorative. Traefik also runs here so the ingress address is
# fixed and known.
#
# Because all four agents share one host, three things must be unique per
# client or they collide at runtime:
#   1. data_dir         — otherwise the agents fight over the same node state
#   2. ports            — HTTP and RPC are bound per agent
#   3. dynamic port range — otherwise two clients hand the same host port to
#                           two different allocations, which fails sporadically
#                           and looks like a networking bug
# The third is the one that deploys fine and breaks later.

name       = "client-1"
region     = "global"
datacenter = "dc1"
data_dir   = "/opt/nomad/data/client-1"
bind_addr  = "0.0.0.0"
log_level  = "INFO"

server {
  enabled = false
}

client {
  enabled = true
  servers = ["127.0.0.1:4647"]

  node_class = "data"

  meta {
    role    = "data"
    storage = "true"
    ingress = "true"
  }

  # Resource capacity must be declared, for two independent reasons.
  #
  # 1. Nomad cannot fingerprint CPU frequency on arm64 — /proc/cpuinfo has no
  #    MHz field, only BogoMIPS — so cpu.totalcompute fingerprints as 0. A
  #    client reporting zero compute passes every health check and then fails
  #    every placement with "dimension exhausted: cpu", forever. It looks like
  #    a healthy cluster that silently refuses all work.
  #
  # 2. All three clients share one VM's hardware. Left to fingerprint, each
  #    would independently claim the full 4 cores and all of RAM, so the
  #    scheduler would believe the cluster has three times the capacity that
  #    physically exists and cheerfully overcommit into the OOM killer.
  #
  # So each client is given an explicit slice of the VM's real capacity, and
  # the three slices sum to slightly less than the whole to leave headroom for
  # the OS, the Docker daemon and the four Nomad agents themselves.
  #
  #   VM total:   4 vCPU x ~3200 MHz (M1 Pro) = 12800 MHz, 8 GiB RAM
  #   Headroom:   ~800 MHz, ~1.2 GiB
  #   client-1:   4000 MHz, 2800 MB   <- data node, carries the stateful jobs
  #   client-2:   4000 MHz, 1950 MB
  #   client-3:   4000 MHz, 1950 MB
  #
  # These are declared capacity, not measured workload sizing. Per-task
  # resource stanzas still have to be justified separately.
  cpu_total_compute = 4000
  memory_total_mb   = 2800

  # Dynamic port range carved out for this client alone. Ranges must not
  # overlap between clients on this host.
  min_dynamic_port = 20000
  max_dynamic_port = 21999

  # cpuset management writes under this cgroup. Sharing one parent across
  # co-located clients lets them interfere with each other's CPU accounting.
  cgroup_parent = "/nomad-client-1"

  reserved {
    # Keep allocations away from the ports the agents themselves bind, and
    # from SSH. Nomad will not hand these out even if a range covers them.
    reserved_ports = "22,4646-4648,5646-5647,5656-5657,5666-5667"
  }

  # Static host volumes. The paths must already exist when the agent starts;
  # the provisioner creates them before enabling this unit.
  host_volume "pgdata" {
    path      = "/opt/nomad/volumes/pgdata"
    read_only = false
  }

  host_volume "redisdata" {
    path      = "/opt/nomad/volumes/redisdata"
    read_only = false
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
  http = 5646
  rpc  = 5647
}

telemetry {
  collection_interval        = "5s"
  disable_hostname           = true
  prometheus_metrics         = true
  publish_allocation_metrics = true
  publish_node_metrics       = true
}
