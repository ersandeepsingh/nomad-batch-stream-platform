# fraud-scorer producer — the replay clock.
#
# A PARAMETERIZED batch job, not a service. Replay is something an operator
# triggers with a chosen rate and row count, not a process that should be
# running continuously:
#
#   nomad job dispatch -meta rate=100x -meta limit=50000 fraud-producer
#
# Making it a Nomad job rather than a laptop script means the replay is
# reproducible from a clean checkout and runs on the cluster it is loading,
# which is the point of interpretation I8 in docs/acceptance.md.

variable "image_tag" {
  type        = string
  description = "Image tag produced by `make build`."
}

job "fraud-producer" {
  type        = "batch"
  datacenters = ["dc1"]

  constraint {
    attribute = "${node.class}"
    value     = "compute"
  }

  # Dispatch parameters. `rate` and `limit` are optional so a bare
  # `nomad job dispatch fraud-producer` replays everything as fast as Redis
  # accepts it.
  parameterized {
    payload       = "forbidden"
    meta_optional = ["rate", "limit"]
  }

  # The replay CSV is ~1.85M rows and lives on the data node's host volume,
  # so the producer has to run where it can read it.
  #
  # NOTE: this contradicts the compute-node constraint above unless the volume
  # is reachable from compute nodes. It is: all four agents share one VM's
  # filesystem in this topology, and `replaydata` is declared on every client
  # for exactly that reason. On separate machines this would need object
  # storage instead — recorded as a limitation in ADR-002's cost section.
  group "producer" {
    count = 1

    restart {
      # A failed replay should surface, not silently retry from the beginning
      # and double-publish everything.
      attempts = 0
      mode     = "fail"
    }

    volume "replaydata" {
      type      = "host"
      source    = "replaydata"
      read_only = true
    }

    task "producer" {
      driver = "docker"

      config {
        image      = "fraud-scorer:${var.image_tag}"
        entrypoint = ["/usr/local/bin/fraud-producer"]
      }

      volume_mount {
        volume      = "replaydata"
        destination = "/data"
        read_only   = true
      }

      kill_signal  = "SIGTERM"
      kill_timeout = "20s"

      env {
        REPLAY_FILE  = "/data/card_replay.csv"
        REDIS_STREAM = "transactions"

        # Dispatch meta with defaults. NOMAD_META_* is empty when the key was
        # not supplied, and the producer's own flag defaults take over.
        REPLAY_RATE  = "${NOMAD_META_rate}"
        REPLAY_LIMIT = "${NOMAD_META_limit}"
      }

      template {
        destination = "secrets/deps.env"
        env         = true

        data = <<-EOT
          {{- range nomadService "redis" }}
          REDIS_ADDR={{ .Address }}:{{ .Port }}
          {{- end }}
        EOT
      }

      resources {
        # The producer streams a CSV and pipelines XADDs. It holds one batch
        # at a time, so memory is flat regardless of file size.
        cpu    = 500
        memory = 64
      }
    }
  }
}
