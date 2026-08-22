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
        ]
      }

      volume_mount {
        volume      = "redisdata"
        destination = "/data"
        read_only   = false
      }

      resources {
        cpu    = 200
        memory = 256
      }
    }
  }
}
