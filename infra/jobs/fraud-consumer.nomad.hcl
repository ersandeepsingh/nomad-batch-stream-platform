# fraud-scorer consumer — the stateful stream consumer.
#
# This is the job the brief calls "the interesting one". Nomad's default update
# strategy assumes a service you can drain connections from; this holds
# claimed-but-unacked stream entries instead, so the rollout strategy has to be
# built rather than configured. ADR-009 records the reasoning; the mechanism is
# split between this file and the SIGTERM handler in the consumer.
#
# What makes a rollout safe here, in order of importance:
#
#   1. Correctness does NOT depend on the drain. Entries are acked only after
#      the database commit, and trans_num is a primary key, so a botched drain
#      re-scores rather than losing anything. The drain is a latency
#      optimisation, not the safety mechanism.
#   2. kill_timeout exceeds the drain budget, so SIGTERM has time to work.
#   3. max_parallel = 1 keeps the rest of the group consuming throughout.
#   4. XAUTOCLAIM inside the consumer recovers anything a hard kill orphaned.

variable "image_tag" {
  type        = string
  description = "Image tag produced by `make build`."
}

variable "service_version" {
  type        = string
  default     = "v2"
  description = "Bumped to trigger a rolling deploy. No-op for scoring."
}

job "fraud-consumer" {
  type        = "service"
  datacenters = ["dc1"]

  constraint {
    attribute = "${node.class}"
    value     = "compute"
  }

  group "consumers" {
    # Scaled to 1 -> 3 -> 1 in the demo. Redis distributes undelivered entries
    # across the group's consumers, so scaling needs no coordination from us.
    count = 2

    spread {
      attribute = "${node.unique.name}"
    }

    # Deregister before the process is signalled, so Prometheus and the
    # synchronous /score route stop targeting an allocation that is about to
    # start draining.
    shutdown_delay = "5s"

    update {
      # One at a time. With count = 2 this always leaves a consumer reading,
      # so the stream never goes entirely unattended during a deploy — that is
      # what keeps the lag spike bounded rather than a cliff.
      max_parallel = 1

      # `checks`, not `task_states`: a replacement counts as healthy only once
      # its /readyz reports Postgres, Redis and the model all working. Without
      # this, Nomad would consider a container "healthy" the instant it
      # started and move on to kill the next one.
      health_check     = "checks"
      min_healthy_time = "15s"
      healthy_deadline = "2m"
      auto_revert      = true

      # No canary. A consumer serves no request traffic to canary against, and
      # a canary would join the consumer group and start taking real entries —
      # so a "canary" here is just an extra consumer, not an isolated test.
    }

    network {
      port "http" {
        to = 8080
      }
    }

    service {
      provider = "nomad"
      name     = "fraud-consumer"
      port     = "http"

      # The synchronous scoring endpoint, exposed through Traefik. The consumer
      # loop and this route share one model instance in one process.
      tags = [
        "traefik.enable=true",
        "traefik.http.routers.fraud.rule=PathPrefix(`/fraud`)",
        "traefik.http.routers.fraud.entrypoints=web",
        "traefik.http.routers.fraud.middlewares=fraud-strip@nomad",
        "traefik.http.middlewares.fraud-strip.stripprefix.prefixes=/fraud",
        "metrics",
      ]

      check {
        name     = "fraud-consumer-ready"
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

    task "consumer" {
      driver = "docker"

      config {
        image      = "fraud-scorer:${var.image_tag}"
        ports      = ["http"]
        entrypoint = ["/usr/local/bin/fraud-consumer"]
      }

      # Must exceed the consumer's own 20s drain budget plus the 10s HTTP
      # shutdown grace. Too short and Docker kills mid-drain: still correct,
      # because unacked entries are redelivered and deduped, but it converts a
      # clean handover into a redelivery burst for no reason.
      kill_signal  = "SIGTERM"
      kill_timeout = "45s"

      env {
        LISTEN_ADDR  = ":8080"
        REDIS_STREAM = "transactions"
        REDIS_GROUP  = "fraud-scorers"

        # Entries read and committed together. Larger batches amortise the
        # database round trip but widen the window of work redone after a
        # crash.
        FRAUD_BATCH_SIZE = "200"

        # Bounds how long XREADGROUP waits, and therefore how quickly a
        # shutdown signal is noticed.
        FRAUD_BLOCK_TIMEOUT = "2s"

        # How long an entry must sit unacked in a departed consumer's name
        # before another may XAUTOCLAIM it. Comfortably above kill_timeout, so
        # a graceful drain always wins the race against the backstop.
        FRAUD_CLAIM_MIN_IDLE = "60s"

        # Bumped to trigger the rolling-deploy demonstration. Changing this
        # is a no-op for scoring and a real spec change for Nomad.
        SERVICE_VERSION = "${var.service_version}"
      }

      template {
        destination = "secrets/deps.env"
        env         = true
        change_mode = "restart"

        data = <<-EOT
          {{- range nomadService "postgres" }}
          {{- $pg := . }}
          {{- with nomadVar "nomad/jobs" }}
          DATABASE_URL=postgres://platform:{{ .postgres_password }}@{{ $pg.Address }}:{{ $pg.Port }}/platform?sslmode=disable
          {{- end }}
          {{- end }}
          {{- range nomadService "redis" }}
          REDIS_ADDR={{ .Address }}:{{ .Port }}
          {{- end }}
        EOT
      }

      resources {
        # Sized like the batch worker: measured, not guessed. The fraud model
        # is 2 KB of coefficients rather than a 50,000-term vocabulary, so the
        # resident set is dominated by the batch buffer (200 events) and the
        # two connection pools, not by the model.
        cpu        = 300
        memory     = 64
        memory_max = 128
      }
    }
  }
}
