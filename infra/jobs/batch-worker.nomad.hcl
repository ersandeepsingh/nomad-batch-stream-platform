# batch-scorer workers — the pool that drains the chunk queue.
#
# Three allocations spread across two compute nodes. They coordinate only
# through PostgreSQL: no leader election, no membership, no direct
# communication. FOR UPDATE SKIP LOCKED is the entire protocol.
#
# This is the job the worker-failure demo kills. Nothing here makes that safe —
# safety comes from the lease in batch_chunks and the idempotent result write.
# The jobspec just has to not get in the way.

variable "image_tag" {
  type        = string
  description = "Image tag produced by `make build`."
}

job "batch-worker" {
  type        = "service"
  datacenters = ["dc1"]

  constraint {
    attribute = "${node.class}"
    value     = "compute"
  }

  group "workers" {
    count = 3

    # Spread so that killing one node leaves workers running. With count = 3
    # over two nodes this is 2/1; the demo kills an allocation, not a node,
    # but the spread is what makes the node-loss case survivable too.
    spread {
      attribute = "${node.unique.name}"
    }

    # Workers register a service for metrics scraping only, but the delay
    # still matters: it keeps Prometheus from scraping an allocation that is
    # already shutting down and recording a misleading gap.
    shutdown_delay = "3s"

    # No canary. A worker serves no traffic, so there is nothing to canary
    # against — health here means "claiming chunks", which only shows up as
    # throughput. max_parallel = 1 keeps at least two workers draining
    # throughout a deploy.
    update {
      max_parallel     = 1
      auto_revert      = true
      health_check     = "checks"
      min_healthy_time = "10s"
      healthy_deadline = "2m"
    }

    network {
      port "http" {
        to = 8080
      }
    }

    service {
      provider = "nomad"
      name     = "batch-worker"
      port     = "http"

      # Deliberately NOT exposed through Traefik. This endpoint is metrics and
      # readiness; there is no reason for it to be reachable from outside.
      # Omitting traefik.enable=true is sufficient because the Traefik job
      # sets exposedByDefault=false. The `metrics` tag is what Prometheus's
      # Nomad SD keep-rule matches on.
      tags = ["metrics"]

      check {
        name     = "batch-worker-ready"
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

    task "worker" {
      driver = "docker"

      config {
        image      = "batch-scorer:${var.image_tag}"
        ports      = ["http"]
        entrypoint = ["/usr/local/bin/batch-worker"]
      }

      # The worker only checks for shutdown between chunks, so kill_timeout
      # must exceed the worst-case time to score and commit one chunk. Too
      # short and Docker kills it mid-chunk: still correct, because the lease
      # expires and another worker redoes the work, but it costs a full lease
      # period of latency for no reason.
      kill_signal  = "SIGTERM"
      kill_timeout = "30s"

      env {
        LISTEN_ADDR = ":8080"

        # How long a claim is honoured. This is the upper bound on how long a
        # dead worker's chunk stays stuck, so it trades recovery latency
        # against the risk of declaring a slow-but-alive worker dead. 60s is
        # comfortably above the observed per-chunk time; see the throughput
        # table in the README.
        BATCH_LEASE = "60s"

        # Idle backoff only. A worker that finds a chunk immediately looks for
        # the next one without sleeping.
        BATCH_POLL_INTERVAL = "500ms"

        # Stops a poison chunk from being retried forever. After this many
        # attempts the chunk goes terminal and the job reports failed with
        # partial counts still visible.
        BATCH_MAX_ATTEMPTS = "5"

        # Goroutines scoring rows within one chunk. Left at 0 so it defaults
        # to GOMAXPROCS, which Nomad sets from the CPU allocation below.
        BATCH_CONCURRENCY = "0"
      }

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
        # MEASURED, not guessed. Sampled with `docker stats` across three
        # allocations while draining 120,000 rows:
        #
        #   observed peak RSS   13.8 - 19.7 MiB
        #   observed CPU        13 - 14% of one core while scoring
        #   mean chunk time     0.363s for 2,000 rows (~5,500 rows/sec/worker)
        #
        # An earlier version of this file reserved 256 MB on the reasoning that
        # a 5.6 MB JSON artifact would expand to 40-60 MB of Go maps once the
        # 50,000-term vocabulary and 4 x 50,000 coefficient matrix were live.
        # That estimate was wrong by an order of magnitude — the measurement is
        # what corrected it, which is the whole point of taking one.
        #
        # 64 MB is roughly 3x the observed peak, which covers GC headroom and
        # the fact that RSS is sampled, not tracked continuously. memory_max
        # allows a burst to 128 MB; it is honoured because the provisioner
        # enables scheduler memory oversubscription (without that, Nomad
        # silently ignores memory_max entirely).
        #
        # Peak is bounded by BATCH_CHUNK_SIZE, not by submission size. That is
        # why a 200,000-row job fits in the same 64 MB as a 3-row one.
        #
        # CPU: scoring is a sparse dot product, CPU-bound and parallel across
        # GOMAXPROCS. 500 MHz of the 4,000 declared per compute node, times
        # three allocations, leaves headroom for the API alongside.
        cpu        = 500
        memory     = 64
        memory_max = 128
      }
    }
  }
}
