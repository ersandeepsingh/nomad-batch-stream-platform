# Agent Incidents

Where the coding agent led me wrong, and what I overrode.

Three incidents. Each shipped far enough that a human had to stop it — a reservation that
OOM-looped, a reset that deleted the consumer group, and a demo script that polled a job
id it had never parsed. Nothing here is invented to fill the file.

---

## How to use this file

Add an entry when an agent produced output that was **wrong in a way that mattered**, and I caught and
corrected it. The bar is:

- It would have shipped, or did ship, before being caught.
- I can say specifically *why* it was wrong, not just *that* it was.
- The override was a judgement call, not a typo fix.

Do **not** log: syntax errors the compiler caught immediately, formatting preferences, or anything where
the agent's output was merely different from mine rather than incorrect.

Three or four solid entries is the right length. This is a record of where my judgement was load-bearing,
not a changelog.

### Failure modes worth watching for

The brief names these explicitly, and they are the ones most likely to reach this file:

- Invented stanza fields that Nomad silently ignores or loudly rejects
- Deprecated `service` block syntax carried over from older Nomad versions
- Traefik v2 tags in a v3 configuration
- `template` blocks referencing variables that were never declared
- Config that deploys cleanly and does nothing

The dangerous half of that list is the part that **deploys fine and does nothing**. Anything that fails
loudly gets caught by the compiler or the scheduler; anything that succeeds quietly only gets caught by
someone actually reading it or by an assertion that would have failed. Where an incident falls into that
category, say so — and say what check now exists so it would be caught next time.

---

## Entry template

Copy this block for each incident.

```markdown
## Incident N — <short title>

- **Date:** YYYY-MM-DD
- **Area:** <jobspec | Traefik | Go service | migration | Vagrant | training | observability>
- **Severity:** <would-have-shipped | caught-in-review | caught-at-runtime>
- **Failed loudly?** <yes | no — deployed fine and did nothing>

### What the agent produced

<The actual output, quoted. A code block, not a paraphrase.>

### Why it was wrong

<The specific mechanism. Not "it was outdated" but what the field/tag/behaviour actually does, or
doesn't, in the version we run. Link the documentation or the source that settles it.>

### How I noticed

<What surfaced it — a failed apply, a metric that stayed flat, reading it before running it, a test.
If it was luck, say it was luck.>

### What I did instead

<The correction, and why this version is right.>

### What now prevents a recurrence

<A test, an assertion in the acceptance matrix, a `nomad job validate` step, a rule in
`.cursor/rules/platform-assignment.mdc`, or honestly: nothing, I just have to keep reading it.>
```

---

## Incidents

## Incident 1 — Grafana reserved at 128 MB and OOM-looped

- **Date:** 2026-08-22
- **Area:** observability
- **Severity:** caught-at-runtime
- **Failed loudly?** yes — exit 137, eight restarts, health check never passed

### What the agent produced

```hcl
resources {
  cpu    = 100
  memory = 128
}
```

No `GF_PLUGINS_PREINSTALL_DISABLED`. Grafana 13 downloads extra apps on first boot.

### Why it was wrong

128 MB is a tutorial number. Grafana 13 loads its bundled plugin set *before* it listens;
the first-boot installer then pulls more apps into `/var/lib/grafana/plugins`. Observed
RSS once healthy was **214 MiB**. Nomad's cgroup limit at 128 MB killed the process
during plugin registration. The HTTP check on `/grafana/api/health` was fine — it never
got a process that lived long enough to answer.

### How I noticed

`make deploy` waited 360s and failed: `grafana did not become healthy`. `nomad alloc status`
showed `Exit Code: 137, Exit Message: "OOM Killed"` and `Total Restarts = 8`. Curl against
the alloc port after raising memory returned 200 on the same path the check had been using.

### What I did instead

Reservation **512 MB / memory_max 768 MB**, measured against the 214 MiB RSS.
`GF_PLUGINS_PREINSTALL_DISABLED=true` and plugin admin off — we do not need the extra
apps; the provisioned dashboard is the whole UI.

### What now prevents a recurrence

The jobspec comment records the OOM and the observed RSS. `make platform-status` asserts
Grafana `/api/health` and dashboard `uid=platform` through Traefik, so a silent restart
loop fails the deploy rather than looking "running".

---

## Incident 2 — `DEL` on the Redis stream deleted the consumer group

- **Date:** 2026-08-22
- **Area:** Go service / replay script
- **Severity:** would-have-shipped
- **Failed loudly?** no — `reset=1` returned 0; running consumers then sat in a `NOGROUP` loop with nothing in the script's exit status

### What the agent produced

```bash
redis_cmd DEL transactions
pg_query 'TRUNCATE fraud_alerts, processed_transactions;'
```

`DEL` looks like the obvious "empty the stream" for a clean replay.

### Why it was wrong

Deleting the key deletes the key's metadata, including the consumer group
`fraud-scorers`. `XREADGROUP` against a missing group returns `NOGROUP`. The
already-running consumers do not recreate the group on every error path (they
do now, but they did not at first). The producer can still `XADD` to a new
empty key; the consumers never join it. The reset command itself succeeds.

### How I noticed

After `make replay ARGS="reset=1"`, `XLEN` grew and `processed_transactions`
stayed flat. Consumer logs were `NOGROUP`. `XINFO GROUPS transactions` was empty.

### What I did instead

```bash
redis_cmd XTRIM transactions MAXLEN 0
```

`XTRIM` empties the stream and keeps the group. Consumers see an empty backlog
and keep polling `>`. The consumer also recreates the group if it still sees
`NOGROUP`, so a `DEL` from a debugging shell is recoverable.

### What now prevents a recurrence

The comment in `infra/scripts/replay.sh` names the failure. `make replay` and
`make demo` assert `count(*) = count(DISTINCT trans_num)` after drain — a
`NOGROUP` stall fails that wait instead of printing success on an empty table.

---

## Incident 3 — demo captured the dispatch banner as the job id

- **Date:** 2026-08-23
- **Area:** demo script
- **Severity:** caught-at-runtime
- **Failed loudly?** yes — after 600s of `producer status=unknown`

### What the agent produced

```bash
dispatch_producer() {
  out=$(in_guest nomad job dispatch ...)
  info "$out"   # stdout
  dispatched=$(...parse Dispatched Job ID...)
  printf '%s' "$dispatched"
}

dispatched=$(dispatch_producer max 20000)
wait_producer "$dispatched"
```

And it called Nomad as `/v1/job/fraud-producer/dispatch-…` *without* encoding the
slash, so even a correctly parsed id is the wrong URL.

### Why it was wrong

`info` writes to stdout. Command substitution therefore captured the Nomad
banner (`Dispatched Job ID = …`, `Evaluation ID = …`) plus the id. `wait_producer`
then queried a garbage job path. Dispatched ids are `parent/dispatch-suffix`;
an unencoded slash is an extra path segment, so `/v1/job/${id}` returns nothing
and `.Status` is `unknown`. The producer itself had finished; the script could
not see it.

### How I noticed

Scenes 1–3 of `make demo` passed (120k + worker kill). Scene 4 printed no
dispatch output — it had been swallowed — then looped `status=unknown` for ten
minutes and died. `nomad job status fraud-producer` showed the dispatched job
already `dead`.

### What I did instead

`DISPATCHED_JOB` is a global, not a stdout return. Logs stay on stdout without
being captured. `job_api` encodes `/` as `%2F` before calling the Nomad HTTP API.

### What now prevents a recurrence

`make demo` scene 4 now prints `dispatched job: fraud-producer/dispatch-…` and
waits until that job is `complete`. A broken parse dies immediately
(`could not parse dispatched job id`) instead of polling for 600s.
