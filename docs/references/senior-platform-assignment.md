# Senior Engineer Take-Home: Nomad Platform + Two ML Services

## What this is

Build a small but *real* platform on HashiCorp Nomad: an ingress layer, a data layer, and two services with genuinely different runtime shapes — one batch, one streaming.

**The ML is deliberately trivial.** We are not evaluating model quality, feature engineering, or accuracy. Do not tune anything. We are evaluating how you architect the system around the workloads: job placement, service discovery, state, failure handling, rollouts, and the reasoning behind your choices.

If you find yourself spending more than an hour on the ML, you have misread the assignment.

---

## Timebox

**3 calendar days.**

This is an agent-assisted round — see below. That changes what the timebox means. Writing the code is no longer the constraint, so we have set the scope on the assumption that you are using agents effectively. A submission that would have been ambitious as a hand-written 5-day exercise is roughly the expected output here.

What has *not* changed is that we expect the system to actually work and you to actually understand it. If you run out of time, stop and write down what you would have done — an `ADRs.md` that says *"I used a host volume for Postgres because X; with more time I'd move to CSI because Y"* still scores higher than an undocumented CSI setup that doesn't come up.

---

## Using AI agents

**Use them. Use them heavily.** Claude Code, Cursor, Codex, whatever you work with. This is how the team works and we are not interested in evaluating you under artificial constraints.

Two consequences you should internalise before you start:

**1. Volume of code earns you nothing.** Anyone can generate 4,000 lines of jobspecs and handlers in an afternoon. We will not read your submission and think "that's a lot of work." We will read it and ask whether each piece needed to exist. A tight system with fewer moving parts scores better than a sprawling one, and that gap is *wider* in an agent-assisted round, not narrower.

**2. You own every line, including the ones you didn't write.** Agents are confidently wrong about Nomad in specific, recognisable ways — invented stanza fields, deprecated `service` block syntax, Traefik v2 tags in a v3 config, `template` blocks that reference variables that were never declared. Some of these fail loudly. Some deploy fine and do nothing. Verifying that output is now the actual work, and it is what we are testing.

We will ask you to walk through arbitrary parts of your submission in the interview. "The agent wrote that" is a complete answer to a question about *typing*, and a failing answer to a question about *why*.

**One thing we'd like from you:** keep a short `AGENTS.md` noting where your agent led you wrong and what you overrode. Two or three concrete instances is plenty. We're not checking compliance — this is genuinely the most interesting thing in most submissions, and the candidates who can't name a single instance usually didn't look.

---

## Required stack

| Layer | What to use |
|---|---|
| Orchestrator | Nomad (1.10+ or 2.x; OSS features only — no Enterprise-gated features) |
| Ingress | Traefik v3, configured via the Nomad or Consul provider — not a static file of routes |
| Service discovery | Nomad native SD **or** Consul — your call, justify it |
| Relational store | PostgreSQL |
| Stream / queue | Your choice: Redis Streams, NATS JetStream, Kafka/Redpanda. Justify it. |
| Service language | **Python, Go, or Rust — your choice.** See below. |

Everything must come up on a machine we control. Cloud infra is *not* required — a `Vagrantfile`, multipass script, or docker-compose'd Nomad cluster is all fine. What is required is that it comes up from a clean checkout with a documented command.

**Cluster shape:** at least 3 Nomad client agents, even if they sit on one host. We want placement constraints to actually mean something.

---

## Choosing your language

Pick **Python, Go, or Rust** and write a short paragraph in your ADRs on why. You may use different languages for the two services if you have a reason — say so.

There is no "correct" answer and no bonus for picking the harder one. We are not scoring the language; we are scoring whether you noticed what the choice costs you and planned around it.

Two things the choice actually changes:

**1. How the model crosses the language boundary.** Training happens in Python regardless — nobody should be fitting a logistic regression by hand. If you serve in Go or Rust, you need a story for getting that model into the binary. Reasonable options:

- Export to ONNX via `skl2onnx`, load with `ort` (Rust) or `onnxruntime_go`. Robust, but you now carry a native runtime into your container image and your build.
- Dump the coefficients and vocabulary to JSON and implement the forward pass yourself. For logistic regression this is a dot product and a sigmoid — perhaps 30 lines. Boring, tiny, no native deps.
- Keep a Python sidecar task that does inference over a local socket, with the Go/Rust service handling everything else.

The second option is usually the right call at this scale, and we will say so out loud if you pick it. Picking the first is also fine if you can articulate why you paid for it. Not picking — discovering the problem on day four — is the failure mode.

**2. Your concurrency model for Part 2.** Fanning out 200k rows looks quite different with goroutines, with Tokio, and with Python's process-pool-shaped constraints. This interacts directly with how you size Nomad allocations. Whatever you choose, your resource stanzas should reflect it rather than being copied from a tutorial.

**A note on time:** in an agent-assisted round, all three languages are comfortably achievable in three days, and Rust is not the risk it would have been if you were typing everything yourself. So pick on the merits — the operational properties you want, what the team you're joining would use, what you can defend in the interview — not on what you think you can finish.

The one thing agents genuinely don't rescue you from is a heavyweight native build. If `ort` fights you on linking inside a container, that's a real afternoon regardless of tooling, and it is the kind of thing to notice on day one rather than day three.

---

## Datasets

Both come from Hugging Face. Pull them with `datasets` / `pandas` in a `make data` target — do not commit them to the repo.

### Service A — [`fancyzhx/ag_news`](https://huggingface.co/datasets/fancyzhx/ag_news)

News headlines + descriptions, 4 topic classes (World / Sports / Business / Sci-Tech). Two columns: `text` and `label`. 120,000 train rows and 7,600 test rows.

Why this one: short text, so payloads stay small and the interesting pressure is row *count*, not row size. And 120k rows is right at the scale where "just loop over it in the request handler" stops working — which is the point of Part 2.

```python
from datasets import load_dataset
ds = load_dataset("fancyzhx/ag_news")
```

### Service B — [`pointe77/credit-card-transaction`](https://huggingface.co/datasets/pointe77/credit-card-transaction) (Apache-2.0)

1.85M synthetic card transactions (1.3M train / 556k test) covering roughly 2019–2020. Fully synthetic — the names and addresses are generated, not real people. Columns include:

| Column | Use |
|---|---|
| `trans_date_trans_time`, `unix_time` | Your replay clock — events are already in time order |
| `trans_num` | Unique per transaction. **This is your idempotency key** — you don't need to invent one |
| `amt`, `category`, `merchant` | Your features, plus `city_pop`, `lat`/`long` vs `merch_lat`/`merch_long` if you want a distance feature |
| `is_fraud` | The label. Hold it out of the event payload your producer emits — see below |

Two properties of this dataset that matter for the design:

- **It's severely imbalanced.** Fraud is well under 1% of rows. Your alerting and your dashboards have to be useful in a world where almost nothing fires. Do not "fix" this with resampling to make the model look good — the imbalance is realistic and it's part of the exercise.
- **It has a real time axis.** You can replay at wall-clock speed, at 100×, or as fast as the consumer will take it. Your producer should let us choose.

**Write the producer yourself.** It reads the dataset, strips `is_fraud` from the emitted payload, and publishes to your broker at a configurable rate. Keep the labels somewhere so you can compare predictions against ground truth after the fact — how you do that is part of the design.

---

## Part 1 — The platform

1. Nomad cluster (server + ≥3 clients) with a documented bring-up.
2. Traefik as the single ingress. All external HTTP traffic goes through it. Routes are discovered from service registration, not hand-written.
3. Postgres, deployed by you as a Nomad job, with a deliberate answer for **where its data lives**. Host volume, CSI, dynamic host volume, or "it's ephemeral and here's why that's acceptable for this exercise" — any of these is a valid answer if you argue it.
4. Schema migrations that run as part of deployment, not as a manual step someone remembers to do.
5. The stream/queue broker, likewise as a Nomad job.

---

## Part 2 — Service A: bulk scoring (`batch-scorer`)

A REST service behind Traefik.

**The task:** classify AG News text into one of its 4 topic classes. TF-IDF + logistic regression, trained in Python with scikit-learn, is the expected model — train it once behind a `make train` target and commit or publish the artifact. Serving it is your language's problem, per the section above.

**The API (shape is yours, these are the semantics):**

- `POST /jobs` — accepts a file or JSON array of up to the full 120k training split. Returns immediately with a job id. **Must not block.**
- `GET /jobs/{id}` — status: queued / running / partial counts / done / failed.
- `GET /jobs/{id}/results` — the scored output.

**What we're looking for here:**

- How the work actually gets executed. Do you fan out across Nomad allocations? Dispatch a parameterized batch job per chunk? Run a long-lived worker pool draining a queue? All defensible — we want to see you choose and explain.
- Where job state lives and what happens to an in-flight job when its worker dies. Kill a worker mid-job in your demo and show us.
- Whether a client can safely retry `POST /jobs` without double-processing.
- Backpressure: what happens on the 50th concurrent 200k-row submission.

---

## Part 3 — Service B: streaming classifier (`fraud-scorer`)

A stream consumer, not an HTTP service (though it should expose health and metrics endpoints).

**The task:** score transactions from the card dataset as fraud / not-fraud. Your producer emits events derived from the real columns, minus the label — something like:

```json
{"trans_num": "0b242abb623afc578575680df30655b9",
 "unix_time": 1325376018, "cc_num": "2703186189652095",
 "amt": 4.97, "category": "misc_net", "merchant": "fraud_Rippin, Kub and Mann",
 "city_pop": 3495, "merch_lat": 36.011293, "merch_long": -82.048315}
```

A logistic regression on `amt`, one-hot `category`, `city_pop`, and maybe a haversine distance between cardholder and merchant is plenty — with that few features, the JSON-coefficients approach is trivial in any of the three languages. Flagged transactions land in Postgres.

**What we're looking for here:**

- Delivery semantics. At-least-once with dedup on `trans_num`, or something stronger — state which one you built and how you'd know if it were violated. Since the dataset hands you a real unique key, we expect the dedup story to be concrete rather than hand-waved.
- Consumer group / partition handling, and what happens when you scale the job from 1 → 3 → 1.
- **Rolling deploys of a stateful consumer.** This is the interesting one. Nomad's default update strategy assumes a service you can drain connections from. Show us what you did instead.
- Consumer lag as a first-class, observable number.
- An HTTP endpoint through Traefik for single-transaction synchronous scoring, sharing the model with the consumer. (This was optional in the hand-written version of this brief. It isn't now.)

---

## Cross-cutting requirements

- **Model artifact distribution.** How does the trained model reach an allocation? Baked into the image, `artifact` stanza from object storage, a shared volume? How do you ship a new model without a full redeploy — or do you deliberately require one? If you're serving in Go or Rust, note that a compiled binary makes "just swap the artifact" a different problem than it is in Python.
- **Health checks** that mean something. A `/health` returning 200 unconditionally is worse than no health check; we will read it.
- **Secrets.** The Postgres password must not be in a jobspec in git. Vault is welcome but overkill — Nomad variables are fine.
- **Observability.** Metrics from both services (Prometheus format is easiest). One dashboard or a handful of documented queries answering: is it healthy, how far behind is the consumer, what's the batch throughput. Grafana if you like.
- **A rollout you can demonstrate.** Deploy v2 of either service with zero dropped requests / zero lost events, and show the evidence.

---

## Explicitly NOT required

Please skip these; they cost you time and earn you nothing:

- Model accuracy, hyperparameter tuning, any deep learning
- Auth beyond a static bearer token, if you want one at all
- Real TLS certificates (self-signed or plain HTTP through Traefik is fine)
- Kubernetes, in any capacity
- A frontend
- Multi-region, multi-datacenter, or genuinely HA Postgres — *describe* what you'd do, don't build it
- Comprehensive test coverage. A few tests on the parts you consider risky is the right amount.
- Demonstrating language mastery. We are not reading your code for idiomatic flourish; a plain `net/http` handler or a Flask app is entirely fine.

---

## Deliverables

1. A git repo, with real commit history.
2. `README.md` — bring-up in one documented command sequence, plus how to run the demo.
3. `ADRs.md` — 6–10 short decision records. Format: decision, alternatives considered, why, what it costs you. This is the single highest-weighted artifact. Write these yourself; an agent will produce ADRs that read beautifully and record no decision, and we can tell.
4. `AGENTS.md` — a few notes on where your agent misled you and what you overrode.
5. All Nomad jobspecs, Traefik config, migrations, and the producer/load scripts.
6. `docs/architecture.md` with one diagram. Boxes and arrows in ASCII, Excalidraw, or Mermaid — no preference.
7. A short walkthrough (Loom, asciinema, or a `DEMO.md` with commands + expected output) showing: cluster up, a 120k-row batch job submitted and completed, a worker killed mid-job, the stream replaying with lag visible, one rolling deploy.

---

## Two questions to answer in the README

Short paragraphs, not essays:

1. This runs on 3 nodes with a toy dataset. Which part breaks first at 100× the volume, and what would you change?
2. Name the piece of this you're least happy with, and what a real version looks like.
