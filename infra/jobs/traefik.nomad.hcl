# Traefik v3 — the single external ingress.
#
# There is no static route file anywhere in this repository, by requirement:
# "Routes are discovered from service registration, not hand-written." Every
# flag below configures the provider, the entrypoints and observability. Not
# one of them names a route, a host, or a backend. Routes appear only because
# a job registered a Nomad service carrying `traefik.*` tags.
#
# Pinned to client-1 so the ingress address is fixed and known. The Lima VM
# forwards guest :80 to host :8080, so everything external enters here.

job "traefik" {
  type        = "service"
  datacenters = ["dc1"]

  # The ingress address must be stable, so this is deliberately not a `system`
  # job spread over every node. One node owns port 80.
  constraint {
    attribute = "${node.class}"
    value     = "data"
  }

  group "ingress" {
    count = 1

    # Deregister from service discovery, then wait before killing the process.
    # Without this Nomad does both at once and any request already in flight
    # through the ingress is dropped — which would quietly undermine the
    # "zero dropped requests" claim the rollout demo has to make. Nomad warns
    # about a missing shutdown_delay on job submit; the warning is right.
    shutdown_delay = "5s"

    update {
      max_parallel     = 1
      health_check     = "checks"
      min_healthy_time = "10s"
      healthy_deadline = "2m"
      auto_revert      = true
    }

    restart {
      attempts = 3
      interval = "5m"
      delay    = "15s"
      mode     = "delay"
    }

    network {
      # The only port on this cluster that external traffic may enter through.
      port "web" {
        static = 80
        to     = 80
      }

      # Dashboard, API and /ping. Separate from `web` so that operational
      # surface is never reachable from the public entrypoint.
      port "admin" {
        static = 8081
        to     = 8081
      }
    }

    service {
      provider = "nomad"
      name     = "traefik"
      port     = "admin"

      # `metrics` is the scrape opt-in. The admin port already serves
      # /metrics via --metrics.prometheus.entrypoint=traefik.
      tags = ["metrics"]

      # A real check: /ping is served by Traefik's own ping handler and only
      # answers once the server is actually accepting requests. This is not a
      # TCP probe and not an unconditional 200 from our own code.
      check {
        name     = "traefik-ping"
        type     = "http"
        path     = "/ping"
        interval = "10s"
        timeout  = "2s"

        check_restart {
          limit = 3
          grace = "30s"
        }
      }
    }

    task "traefik" {
      driver = "docker"

      config {
        image = "traefik:v3.7.7"
        ports = ["web", "admin"]

        # Host networking, which is the usual shape for an edge proxy and is
        # load-bearing here for a specific reason.
        #
        # Nomad's docker driver publishes container ports on the node's own
        # address (192.168.5.15:80), not on 0.0.0.0. Lima's port forwarder
        # only forwards listeners bound to 0.0.0.0, so it logged
        # "Not forwarding TCP 192.168.5.15:80" and the ingress was unreachable
        # from the host even though everything inside the VM worked.
        #
        # With host networking Traefik binds 0.0.0.0 directly in the guest,
        # so Lima forwards it. Allocation ports keep the old behaviour and stay
        # unreachable from outside — which is exactly the property we want:
        # Traefik is the only way in.
        network_mode = "host"

        args = [
          # --- entrypoints ---
          #
          # The admin entrypoint MUST be named `traefik`. With
          # `--api.insecure=true`, Traefik serves the dashboard and API on an
          # entrypoint of that exact name, creating it at :8080 if it does not
          # already exist. Naming this one `admin` instead left the dashboard
          # on an unpublished :8080 while /ping answered on :8081 — the health
          # check passed and the API was simply unreachable, with nothing
          # anywhere reporting a problem.
          "--entrypoints.web.address=:80",
          "--entrypoints.traefik.address=:8081",

          # --- Nomad provider: the whole point of this job ---
          "--providers.nomad=true",
          "--providers.nomad.endpoint.address=http://${attr.unique.network.ip-address}:4646",

          # Event-driven rather than polling on an interval, so a new service
          # is routable within a second instead of up to fifteen.
          "--providers.nomad.watch=true",

          # CRITICAL: this defaults to TRUE. Left alone, Traefik publishes a
          # route for every registered Nomad service — including PostgreSQL
          # and Redis, which would put the database behind the public
          # entrypoint. Opt-in only: a service is routed if, and only if, it
          # carries traefik.enable=true.
          "--providers.nomad.exposedByDefault=false",

          # --- dashboard and health, on the admin entrypoint only ---
          "--api.dashboard=true",
          "--api.insecure=true",
          "--ping=true",
          "--ping.entrypoint=traefik",

          # --- observability ---
          # Prometheus metrics for the ingress itself; Prometheus will scrape
          # this once it exists.
          "--metrics.prometheus=true",
          "--metrics.prometheus.entrypoint=traefik",
          "--accesslog=true",
          "--log.level=INFO",
        ]
      }

      resources {
        cpu    = 200
        memory = 128
      }
    }
  }
}
