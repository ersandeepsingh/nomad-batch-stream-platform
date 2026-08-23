# Demo walkthrough

The five scenes the brief asks for, as commands plus the output they have to
produce. `make demo` runs the same scenes and fails if any assertion does not
hold. This file is the copy-paste version.

Prerequisites (once per machine):

```bash
make doctor
make up && make cluster-status
make data && make build && make deploy && make platform-status
make stage-replay && make load-labels
```

Then either `make demo` or the scenes below. Grafana is at
<http://127.0.0.1:8080/grafana>; Prometheus at
<http://127.0.0.1:8080/prometheus>.

---

## 1. Cluster up

```bash
make cluster-status
make platform-status
```

Expected: 1 server, 3 ready clients (1 `data` + 2 `compute`), volumes on
`client-1` only. Postgres, Redis, Traefik, Prometheus and Grafana on the data
node. Batch and fraud services on compute. Nine Prometheus targets `up`. No
ingress route for postgres or redis.

---

## 2. 120,000-row batch submitted and completed

The file is the full AG News training split, already written as NDJSON by an
earlier `make data` (or by `make demo` if the parquet exists and the NDJSON
does not).

```bash
curl -sS -X POST http://127.0.0.1:8080/batch/jobs \
  -H 'Content-Type: application/x-ndjson' \
  -H "Idempotency-Key: demo-120k-$(date +%s)" \
  --data-binary @data/agnews_train.ndjson
```

Expected: HTTP 202 in about two seconds, `total_rows: 120000`, `status: queued`.
The handler streams the body and does not score. Polling immediately afterwards
must show `running` with `scored_rows` still well below 120000.

```bash
curl -sS "http://127.0.0.1:8080/batch/jobs/$JOB"
```

A retry with the same `Idempotency-Key` returns the original job id and 200.

---

## 3. Worker killed mid-job

Do this during scene 2, not after it. Wait until at least one chunk is scored,
then SIGKILL a worker. Recovery is the lease: the dead allocation's claimed
chunk is untouchable until `BATCH_LEASE` (60 s) expires. A survivor then
reclaims it. Results are keyed by `(job_id, row_id)`, so the chunk running
twice still writes one row.

```bash
ALLOC=$(# a running batch-worker allocation)
# from inside the guest:
nomad alloc signal -s SIGKILL "$ALLOC"
```

Expected, once the job finishes:

```
status=done  scored_rows=120000
rows=120000  distinct_rows=120000  unscored=0
```

A stall of about 60 seconds with one chunk still `claimed` is the lease, not
a hang. This does **not** prove node failure: four agents share one kernel.

---

## 4. Stream replaying with lag visible

Lag is Redis's own undelivered count (`XINFO GROUPS` → `lag`), exported as
`fraud_consumer_lag_entries`. At `rate=max` a live consumer often drains
faster than a one-second poll, so the demo makes the number unambiguous:
stop the consumers, publish, show the backlog, start them again, watch it
drain to zero.

```bash
nomad job scale fraud-consumer 0
make replay ARGS="rate=max limit=20000 reset=1"
# XLEN transactions == 20000 and processed_transactions == 0
# that difference is the lag
nomad job scale fraud-consumer 2
# wait until lag=0 and count(*) = count(DISTINCT trans_num) = 20000
```

```bash
curl -sG http://127.0.0.1:8080/prometheus/api/v1/query \
  --data-urlencode 'query=fraud_consumer_lag_entries'
```

Expected after the drain: lag `0`, 20,000 distinct rows, sampled stream
entry has **no** `is_fraud` field. Grafana row 2 is this gauge.

---

## 5. One rolling deploy

Nomad's default update assumes drainable connections. The consumer holds
claimed-but-unacked stream entries, so the jobspec sets `kill_timeout` above
the drain, `max_parallel = 1`, and readiness keyed off `/readyz`. Safety is
ack-after-commit plus the `trans_num` primary key, not the drain.

`SERVICE_VERSION` is a Nomad variable. Changing it is a no-op for scoring and
a real spec change for the scheduler.

```bash
# during an active replay
nomad job run -var=image_tag=$(cat .tmp-image-tag) \
              -var=service_version=demo-<timestamp> \
              infra/jobs/fraud-consumer.nomad.hcl
```

Expected: deployment `successful` (placed 1 / healthy 1 → placed 2 / healthy 2
with `count = 2`). `count(*) = count(DISTINCT trans_num)` unchanged across
the cutover. `POST /fraud/score` returns 200 on the brief's sample
transaction afterwards.

The batch-api canary (a request generator recording zero non-2xx) is not
part of this walkthrough. The brief asks for one rolling deploy; this is it.
