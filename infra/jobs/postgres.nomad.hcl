# PostgreSQL — the durable store for batch job state and fraud results.
#
# Placement is forced, not suggested: this job claims the `pgdata` static host
# volume, and only client-1 declares it. The scheduler filters the two compute
# nodes with "missing compatible host volumes", so there is no configuration
# mistake that could land the database on a node without its data.
#
# The password is never in this file. It is read at render time from a Nomad
# variable; see infra/scripts/deploy.sh for how it is seeded.

job "postgres" {
  # `service` rather than `system`: exactly one instance, rescheduled if it
  # dies, never one-per-node.
  type        = "service"
  datacenters = ["dc1"]

  # Redundant with the volume requirement below — the volume alone already
  # pins this to client-1 — but stated explicitly so the intent survives
  # someone later moving the volume.
  constraint {
    attribute = "${node.class}"
    value     = "data"
  }

  group "db" {
    count = 1

    # Deregister from service discovery before killing the process, so
    # consumers see the endpoint disappear rather than discovering it by
    # having a connection cut mid-query.
    shutdown_delay = "5s"

    # A stateful singleton cannot run two copies against one data directory.
    # max_parallel = 1 with auto_revert means an update stops the old
    # allocation before starting the new one, and rolls back if the
    # replacement never goes healthy.
    update {
      max_parallel     = 1
      health_check     = "checks"
      min_healthy_time = "15s"
      healthy_deadline = "3m"
      auto_revert      = true
    }

    # Do not migrate this allocation to another node on drain. There is
    # nowhere else for it to go: the data is on client-1's filesystem.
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
      # A static port for a pinned singleton. Consumers still discover it
      # through Nomad service discovery (see the migration job's template);
      # the fixed port exists so operational tooling — psql, pg_dump, a
      # debugging shell — can reach it without a service lookup.
      port "db" {
        static = 5432
        to     = 5432
      }
    }

    volume "pgdata" {
      type      = "host"
      source    = "pgdata"
      read_only = false
    }

    service {
      provider = "nomad"
      name     = "postgres"
      port     = "db"

      # Nomad's native service discovery supports only `tcp` and `http`
      # checks; `script` checks require Consul, and there is no Consul here
      # (ADR-003). A TCP check therefore proves the port is accepting
      # connections, which is weaker than proving the database answers
      # queries — PostgreSQL binds its port during startup while still
      # recovering.
      #
      # That gap is closed in two places rather than pretended away:
      #   - the migration job runs `pg_isready` and then real SQL on every
      #     deploy, so a database that listens but cannot serve fails the
      #     deployment loudly;
      #   - each service's own /readyz will run a real query, which is where
      #     a dependency check can actually mean something.
      check {
        name     = "postgres-tcp"
        type     = "tcp"
        interval = "10s"
        timeout  = "2s"

        # A failing check restarts the allocation rather than merely turning
        # the dashboard red.
        check_restart {
          limit           = 3
          grace           = "60s"
          ignore_warnings = false
        }
      }
    }

    task "postgres" {
      driver = "docker"

      config {
        image = "postgres:17.11-alpine"
        ports = ["db"]

        args = [
          # Log every connection failure and slow statement; without this the
          # container is silent about exactly the things worth seeing.
          "-c", "log_min_duration_statement=1000",
          "-c", "log_connections=on",
          "-c", "log_disconnections=on",
        ]
      }

      volume_mount {
        volume      = "pgdata"
        destination = "/var/lib/postgresql/data"
        read_only   = false
      }

      env {
        # PGDATA must be a SUBDIRECTORY of the mount, not the mount itself.
        # The postgres image refuses to initialise into a directory that is
        # not empty, and a host volume mount point is never guaranteed to be.
        PGDATA = "/var/lib/postgresql/data/pgdata"

        POSTGRES_USER = "platform"
        POSTGRES_DB   = "platform"

        # Trust nothing on the local socket either; the password is required
        # for every connection, including from inside the container.
        POSTGRES_HOST_AUTH_METHOD = "scram-sha-256"
        POSTGRES_INITDB_ARGS      = "--auth-host=scram-sha-256 --auth-local=scram-sha-256"
      }

      # The secret. Rendered into the task's private secrets directory and
      # loaded as an environment variable. The value lives in a Nomad
      # variable, so `git grep` for it finds nothing.
      template {
        destination = "secrets/db.env"
        env         = true
        change_mode = "restart"

        data = <<-EOT
          {{- with nomadVar "nomad/jobs" -}}
          POSTGRES_PASSWORD={{ .postgres_password }}
          {{- end }}
        EOT
      }

      resources {
        cpu    = 500
        memory = 512
      }
    }
  }
}
