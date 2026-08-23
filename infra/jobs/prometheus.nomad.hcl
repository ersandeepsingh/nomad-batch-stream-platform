# Prometheus — discovers scrape targets from Nomad native SD.
#
# Pinned to the data node because that is where the rest of the control
# plane already lives, and because Lima only forwards Traefik. The UI is
# reached at /prometheus through Traefik, not on an allocation port.
#
# Storage is ephemeral. Dashboards and scrape config live in git; losing
# the TSDB on a restart is acceptable for a local demo (gap G6). A host
# volume would be a new ADR-004 decision, not a silent addition here.

job "prometheus" {
  type        = "service"
  datacenters = ["dc1"]

  constraint {
    attribute = "${node.class}"
    value     = "data"
  }

  group "metrics" {
    count = 1

    shutdown_delay = "5s"

    update {
      max_parallel     = 1
      health_check     = "checks"
      min_healthy_time = "10s"
      healthy_deadline = "3m"
      auto_revert      = true
    }

    restart {
      attempts = 3
      interval = "5m"
      delay    = "15s"
      mode     = "delay"
    }

    network {
      port "http" {
        to = 9090
      }
    }

    service {
      provider = "nomad"
      name     = "prometheus"
      port     = "http"

      # Exposed through Traefik so the UI is reachable from the host. Lima
      # does not forward allocation ports. No strip-prefix: Prometheus is
      # configured with --web.route-prefix=/prometheus and serves itself
      # under that path.
      #
      # Deliberately no `metrics` tag. Self-scrape uses a static target
      # with metrics_path=/prometheus/metrics; the Nomad-SD keep rule
      # would otherwise hit /metrics and 404.
      tags = [
        "traefik.enable=true",
        "traefik.http.routers.prometheus.rule=PathPrefix(`/prometheus`)",
        "traefik.http.routers.prometheus.entrypoints=web",
      ]

      # /-/ready is Prometheus's own readiness: config loaded, not
      # starting. Prefixed because of route-prefix. This is not an
      # unconditional 200 we wrote.
      check {
        name     = "prometheus-ready"
        type     = "http"
        path     = "/prometheus/-/ready"
        interval = "10s"
        timeout  = "3s"

        check_restart {
          limit = 3
          grace = "60s"
        }
      }
    }

    task "prometheus" {
      driver = "docker"

      config {
        image = "prom/prometheus:v3.14.0"
        ports = ["http"]

        args = [
          "--config.file=/local/prometheus.yml",
          "--storage.tsdb.path=/prometheus",
          "--storage.tsdb.retention.time=6h",
          "--web.console.libraries=/usr/share/prometheus/console_libraries",
          "--web.console.templates=/usr/share/prometheus/consoles",
          "--web.external-url=http://127.0.0.1:8080/prometheus",
          "--web.route-prefix=/prometheus",
        ]
      }

      env {
        NOMAD_API = "${attr.unique.network.ip-address}:4646"
      }

      # file() is the source of truth. The placeholder is swapped for the
      # consul-template env lookup so the Nomad HTTP address is the node's
      # own, not a hardcoded guest IP.
      template {
        destination = "local/prometheus.yml"
        change_mode = "restart"
        data        = replace(file("../prometheus/prometheus.yml"), "NOMAD_API_PLACEHOLDER", "{{ env \"NOMAD_API\" }}")
      }

      resources {
        # MEASURED. docker stats after a full scrape cycle of 9 targets:
        # observed RSS 41 MiB. 256 MB is ~6x headroom for TSDB growth
        # across a 6h retention window on a demo cluster.
        cpu    = 200
        memory = 256
      }
    }
  }
}
