# Grafana — one provisioned dashboard, reached at /grafana through Traefik.
#
# Pinned to the data node next to Prometheus. State is ephemeral: the
# dashboard JSON and the datasource are provisioned from git on every
# start, so losing the SQLite database is a refresh, not a rebuild.
# Adding a host volume here would be rewriting ADR-004, not a shortcut.

job "grafana" {
  type        = "service"
  datacenters = ["dc1"]

  constraint {
    attribute = "${node.class}"
    value     = "data"
  }

  group "dash" {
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
        to = 3000
      }
    }

    service {
      provider = "nomad"
      name     = "grafana"
      port     = "http"

      # No strip-prefix. Grafana is told to serve from /grafana, so the
      # path that arrives must still have that prefix.
      tags = [
        "traefik.enable=true",
        "traefik.http.routers.grafana.rule=PathPrefix(`/grafana`)",
        "traefik.http.routers.grafana.entrypoints=web",
      ]

      # Grafana's own health endpoint. With serve-from-sub-path the
      # process answers under /grafana. This is not an unconditional 200
      # we wrote — database=ok is Grafana's check of its own store.
      check {
        name     = "grafana-health"
        type     = "http"
        path     = "/grafana/api/health"
        interval = "10s"
        timeout  = "3s"

        check_restart {
          limit = 3
          grace = "60s"
        }
      }
    }

    task "grafana" {
      driver = "docker"

      config {
        image = "grafana/grafana:13.2.0"
        ports = ["http"]
      }

      env {
        GF_SERVER_HTTP_PORT              = "3000"
        GF_SERVER_ROOT_URL               = "http://127.0.0.1:8080/grafana"
        GF_SERVER_SERVE_FROM_SUB_PATH    = "true"
        GF_AUTH_ANONYMOUS_ENABLED        = "true"
        GF_AUTH_ANONYMOUS_ORG_ROLE       = "Viewer"
        GF_AUTH_DISABLE_LOGIN_FORM       = "true"
        GF_USERS_ALLOW_SIGN_UP           = "false"
        GF_ANALYTICS_REPORTING_ENABLED   = "false"
        GF_ANALYTICS_CHECK_FOR_UPDATES   = "false"
        GF_PATHS_PROVISIONING            = "/local/provisioning"
        GF_UNIFIED_ALERTING_ENABLED      = "false"
        # Grafana 13 preinstalls extra apps on first boot. That download is
        # what pushed the first 128 MB reservation into OOM. We do not need
        # them; the provisioned dashboard is the whole UI.
        GF_PLUGINS_PREINSTALL_DISABLED   = "true"
        GF_PLUGINS_PLUGIN_ADMIN_ENABLED  = "false"
      }

      # Blocks until the prometheus service exists, then points Grafana
      # at the discovered address. A move of Prometheus restarts this
      # task rather than leaving a stale URL in the provisioned file.
      template {
        destination = "local/provisioning/datasources/datasource.yml"
        change_mode = "restart"

        data = <<-EOT
          apiVersion: 1
          datasources:
            - name: Prometheus
              uid: prometheus
              type: prometheus
              access: proxy
              url: {{ range nomadService "prometheus" }}http://{{ .Address }}:{{ .Port }}/prometheus{{ end }}
              isDefault: true
              editable: false
        EOT
      }

      template {
        destination = "local/provisioning/dashboards/dashboards.yml"
        change_mode = "noop"
        data        = file("../grafana/provisioning/dashboards/dashboards.yml")
      }

      # The dashboard JSON uses Grafana's {{job}} legend syntax. Those
      # must not be interpreted as consul-template actions, so the
      # delimiters are moved off the default.
      template {
        destination     = "local/dashboards/platform.json"
        change_mode     = "restart"
        left_delimiter  = "[["
        right_delimiter = "]]"
        data            = file("../grafana/dashboards/platform.json")
      }

      resources {
        # MEASURED. 128 MB OOM-killed (exit 137) during first-boot plugin
        # install. After raising the reservation and disabling preinstall,
        # observed RSS was 210 MiB once healthy. 512 / 768 leaves headroom
        # for a noisy start without inviting another OOM loop.
        cpu        = 100
        memory     = 512
        memory_max = 768
      }
    }
  }
}
