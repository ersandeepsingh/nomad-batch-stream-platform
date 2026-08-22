# Redis — the event broker for the fraud stream (ADR-006).
#
# Pinned to client-1 by its claim on the `redisdata` static host volume, the
# same mechanism that pins PostgreSQL.
#
# Persistence matters here in a way it does not for a cache. The consumer only
# XACKs an entry after its database commit, so un-acked entries in the pending
# list are the record of work in flight. Losing them on a restart would silently
# drop events and quietly break the at-least-once claim in ADR-007.

job "redis" {
  type        = "service"
  datacenters = ["dc1"]

  constraint {
    attribute = "${node.class}"
    value     = "data"
  }

  group "broker" {
    count = 1

    # Deregister before killing, so a consumer sees the endpoint go away
    # rather than losing a connection mid-XREADGROUP.
    shutdown_delay = "5s"

    update {
      max_parallel     = 1
      health_check     = "checks"
      min_healthy_time = "10s"
      healthy_deadline = "2m"
      auto_revert      = true
    }

    migrate {
      max_parallel = 0
    }

    restart {
      attempts = 3
      interval = "5m"
      delay    = "15s"
      mode     = "delay"
    }

    network {
      port "redis" {
        static = 6379
        to     = 6379
      }
    }

    volume "redisdata" {
      type      = "host"
      source    = "redisdata"
      read_only = false
    }

    service {
      provider = "nomad"
      name     = "redis"
      port     = "redis"

      # As with PostgreSQL, Nomad native SD offers only tcp and http checks.
      # A TCP check on Redis is a closer proxy for health than it is on
      # PostgreSQL — Redis binds its port after loading the AOF — but it still
      # does not prove the server answers commands. The consumer's /readyz
      # will PING for real.
      check {
        name     = "redis-tcp"
        type     = "tcp"
        interval = "10s"
        timeout  = "2s"

        check_restart {
          limit = 3
          grace = "30s"
        }
      }
    }

    task "redis" {
      driver = "docker"

      config {
        image = "redis:8.6.5-alpine"
        ports = ["redis"]

        command = "redis-server"
        args = [
          "--dir", "/data",

          # Append-only file, fsynced once per second. `always` would be
          # durable per write and far too slow for a replay at max rate;
          # `no` would leave durability to the OS. `everysec` bounds worst
          # case loss to one second of entries, which the dedup key makes
          # recoverable by replaying.
          "--appendonly", "yes",
          "--appendfsync", "everysec",

          # No RDB snapshots. The AOF is the durability story; running both
          # doubles the disk churn for no additional guarantee here, and disk
          # is the scarce resource on this host.
          "--save", "",

          # Never evict. A stream is a log, not a cache: silently dropping
          # entries under memory pressure would break the event-conservation
          # claim the rolling-deploy demo depends on. Refusing writes is a
          # loud failure; evicting is a silent one.
          "--maxmemory-policy", "noeviction",

          # maxmemory MUST be set, and this is why.
          #
          # `maxmemory-policy` alone does nothing without a limit to apply it
          # to. Without this line Redis grew unbounded during a 600k-event
          # replay until the container hit its cgroup limit and the kernel
          # OOM-killed it — observed here as `Exit Code: 137, "OOM Killed"`
          # four times, then a restart backoff. The eviction policy never came
          # into play because Redis never believed it was near a limit.
          #
          # Set below the allocation's memory so Redis reaches its own ceiling
          # first and starts refusing writes — a loud, recoverable failure the
          # producer reports — instead of being killed mid-stream, which loses
          # the un-fsynced tail of the AOF.
          "--maxmemory", "400mb",
        ]
      }

      volume_mount {
        volume      = "redisdata"
        destination = "/data"
        read_only   = false
      }

      resources {
        # Sized for the stream, not for a cache.
        #
        # A full 1.85M-event replay at ~300 bytes per entry is well over
        # 500 MB if nothing trims it, and entries are retained after being
        # consumed so the group can be replayed. 512 MB holds a ~1.3M-entry
        # working set; `--maxmemory 400mb` above makes Redis refuse writes
        # before the cgroup limit is reached.
        #
        # This is a real capacity limit, not a comfortable margin: replaying
        # the whole dataset without trimming will fill it. Documented in
        # ADR-006's cost section rather than papered over.
        cpu        = 200
        memory     = 512
        memory_max = 768
      }
    }
  }
}
