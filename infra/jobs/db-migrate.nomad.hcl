# Schema migrations, run as part of deployment.
#
# Part 1.4 requires migrations to run as a deployment step rather than "a
# manual step someone remembers to do". This is a batch job that `make deploy`
# submits and blocks on: if it exits non-zero, the deploy fails.
#
# Why a batch job rather than a `prestart` task in the API's group:
# a prestart task runs once per allocation, so three batch workers would run
# migrations three times concurrently on every deploy. A batch job runs once
# per deployment, which is what "part of deployment" actually means. When the
# API exists it will gate on schema version rather than re-running migrations.
#
# The SQL is not duplicated here. HCL2's file() reads db/migrations/*.sql at
# job-submission time, so the files on disk are the single source of truth and
# a migration cannot drift from the jobspec that ships it.
#
# ADDING A MIGRATION: write db/migrations/NNN_name.sql and add a matching
# template block below. `make validate-layout` fails if a .sql file exists
# without a corresponding block, so a forgotten wiring is caught offline
# rather than by a migration that silently never runs.

job "db-migrate" {
  type        = "batch"
  datacenters = ["dc1"]

  # Deliberately NOT constrained to the data node. Migrations reach PostgreSQL
  # over the network like any other client, and running them on a compute node
  # proves that: a migration that only works when co-located with the database
  # is hiding a connectivity assumption.
  constraint {
    attribute = "${node.class}"
    value     = "compute"
  }

  group "migrate" {
    count = 1

    # A migration that fails should fail the deploy, not retry forever behind
    # the operator's back. One retry absorbs a genuinely transient connection
    # blip; anything past that is a real problem worth surfacing.
    restart {
      attempts = 1
      interval = "5m"
      delay    = "10s"
      mode     = "fail"
    }

    reschedule {
      attempts  = 1
      interval  = "10m"
      delay     = "15s"
      unlimited = false
    }

    task "migrate" {
      driver = "docker"

      config {
        image   = "postgres:17.11-alpine"
        command = "/bin/sh"
        args    = ["/local/run-migrations.sh"]
      }

      # PostgreSQL's address comes from Nomad native service discovery, not a
      # hardcoded host. This is service discovery doing real work: if the
      # database is rescheduled to a different port, this resolves to the new
      # one with no jobspec change. The template blocks until the service is
      # registered, which also orders this job behind PostgreSQL.
      template {
        destination = "local/pg.env"
        env         = true

        data = <<-EOT
          {{- range nomadService "postgres" }}
          PGHOST={{ .Address }}
          PGPORT={{ .Port }}
          {{- end }}
          PGUSER=platform
          PGDATABASE=platform
        EOT
      }

      # The password, from a Nomad variable. psql reads PGPASSWORD from the
      # environment, so it never appears in a command line or a process list.
      template {
        destination = "secrets/db.env"
        env         = true

        data = <<-EOT
          {{- with nomadVar "nomad/jobs" -}}
          PGPASSWORD={{ .postgres_password }}
          {{- end }}
        EOT
      }

      template {
        destination = "local/run-migrations.sh"
        perms       = "0755"
        data        = file("../scripts/run-migrations.sh")
      }

      # --- migrations, in lexical order -----------------------------------

      template {
        destination = "local/migrations/001_batch.sql"
        data        = file("../../db/migrations/001_batch.sql")
      }

      template {
        destination = "local/migrations/002_fraud.sql"
        data        = file("../../db/migrations/002_fraud.sql")
      }

      resources {
        cpu    = 200
        memory = 128
      }
    }
  }
}
