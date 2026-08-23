# batch-scorer API — accepts submissions, reports status, serves results.
#
# Stateless and horizontally scalable: all job state is in PostgreSQL, so any
# allocation can answer any request. That is what makes the canary rollout in
# this file safe, and it is the same property that makes worker death a
# non-event.

variable "image_tag" {
  type        = string
  description = "Image tag produced by `make build`."
}

job "batch-api" {
  type        = "service"
  datacenters = ["dc1"]

  # Stateless work belongs on compute nodes. The data node is already carrying
  # PostgreSQL, Redis, Traefik and (soon) the observability stack.
  constraint {
    attribute = "${node.class}"
    value     = "compute"
  }

  group "api" {
    count = 2

    # Spread across the compute nodes rather than stacking. With count = 2 and
    # two eligible nodes this gives one allocation each, so losing a node
    # halves capacity instead of removing it.
    spread {
      attribute = "${node.unique.name}"
    }

    # Deregister before the process dies, so Traefik stops routing to this
    # allocation while it can still answer the requests already in flight.
    # Without this a rollout drops requests, which would quietly invalidate
    # the zero-dropped-requests claim.
    shutdown_delay = "5s"

    # Canary rollout: stand up one new allocation, wait for it to be genuinely
    # healthy, then promote. auto_revert means a broken v2 rolls back on its
    # own rather than needing someone watching.
    update {
      max_parallel      = 1
      canary            = 1
      auto_promote      = true
      auto_revert       = true
      health_check      = "checks"
      min_healthy_time  = "10s"
      healthy_deadline  = "2m"
      progress_deadline = "5m"
    }

    network {
      port "http" {
        to = 8080
      }
    }

    service {
      provider = "nomad"
      name     = "batch-api"
      port     = "http"

      # This is the whole ingress configuration for this service. Traefik
      # discovers it; nothing is written in a Traefik config file.
      tags = [
        "traefik.enable=true",
        "traefik.http.routers.batch.rule=PathPrefix(`/batch`)",
        "traefik.http.routers.batch.entrypoints=web",
        "traefik.http.routers.batch.middlewares=batch-strip@nomad",
        "traefik.http.middlewares.batch-strip.stripprefix.prefixes=/batch",
        "metrics",
      ]

      # /readyz, not /healthz. Readiness probes the database for real, so an
      # allocation that cannot reach PostgreSQL is taken out of rotation
      # instead of accepting submissions it cannot persist.
      check {
        name     = "batch-api-ready"
        type     = "http"
        path     = "/readyz"
        interval = "10s"
        timeout  = "3s"

        check_restart {
          limit = 5
          grace = "30s"
        }
      }
    }

    task "api" {
      driver = "docker"

      config {
        image      = "batch-scorer:${var.image_tag}"
        ports      = ["http"]
        entrypoint = ["/usr/local/bin/batch-api"]
      }

      # A 120,000-row ingest must be allowed to finish. kill_timeout has to
      # exceed the server's own 30s shutdown grace or Docker kills the process
      # mid-stream and the client sees a truncated upload.
      kill_signal  = "SIGTERM"
      kill_timeout = "40s"

      env {
        LISTEN_ADDR = ":8080"

        # Largest single submission. The brief's backpressure question is
        # posed at 200k, so the service must survive that; the demo runs at
        # the full 120k AG News training split.
        BATCH_MAX_ROWS = "200000"

        # Total unscored-row budget across all jobs. Beyond this, new
        # submissions get 429 with Retry-After rather than being queued
        # unboundedly. See gap G2: this number is a starting point, not a
        # measured drain rate.
        BATCH_MAX_QUEUE_ROWS = "500000"

        # Bounds a worker's peak memory, and therefore the worker's resource
        # stanza. Not a throughput knob.
        BATCH_CHUNK_SIZE = "2000"
      }

      # Database address from Nomad service discovery, password from a Nomad
      # variable. Neither is written in this file.
      #
      # `$pg` captures the service before `with nomadVar` rebinds the dot —
      # without it, `.Address` inside the `with` resolves against the variable
      # rather than the service and the connection string silently points at
      # the wrong host.
      template {
        destination = "secrets/db.env"
        env         = true
        change_mode = "restart"

        data = <<-EOT
          {{- range nomadService "postgres" }}
          {{- $pg := . }}
          {{- with nomadVar "nomad/jobs" }}
          DATABASE_URL=postgres://platform:{{ .postgres_password }}@{{ $pg.Address }}:{{ $pg.Port }}/platform?sslmode=disable
          {{- end }}
          {{- end }}
        EOT
      }

      resources {
        # MEASURED. Sampled with `docker stats` while ingesting a 27 MB,
        # 120,000-row submission:
        #
        #   observed peak RSS   8.2 MiB during ingest, 3.1 MiB idle
        #   observed CPU        ~11% of one core during ingest
        #   ingest time         ~2.0s for 120,000 rows
        #
        # The API streams the request body and never scores, so memory is
        # dominated by the CopyFrom buffer — bounded by BATCH_CHUNK_SIZE, not
        # by submission size. That is precisely why a 27 MB upload peaks at
        # 8 MiB rather than holding the body in memory.
        #
        # 64 MB leaves ~8x headroom over the observed peak, which covers
        # several concurrent submissions each holding their own chunk buffer.
        cpu        = 300
        memory     = 64
        memory_max = 128
      }
    }
  }
}
