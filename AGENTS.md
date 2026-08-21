# Agent Incidents

Where the coding agent led me wrong, and what I overrode.

**No incidents are recorded yet.** At the time of writing, no application code, Dockerfile, Vagrant
configuration or Nomad jobspec exists — only planning documents — so there has been nothing for an agent
to get wrong. Entries below get added as real incidents happen. Nothing here is invented to fill the
file; a fabricated incident would be worse than an empty one.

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

_None yet — see the note at the top of this file._
