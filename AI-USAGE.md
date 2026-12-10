# AI usage

## Tools and where they were used

- **Claude Code (Claude Opus 5.5), in my terminal.** I used it for all parts:
  - reading the brief and the provided package;
  - writing the harness, app, chart, scripts and workflows;
  - running the commands against the local cluster;
  - drafting the docs.
- **My role:**
  - decisions: the language and framework (Python and FastAPI, after it proposed Go), the
    repo name, which track to do, what to cut;
  - reviewing every diff before it was committed;
  - pushing back when an answer didn't fit the real situation.

Nothing here is taken on the AI's word. Every claim in the docs comes from a command run
against the cluster, or from CI. The `golden-rule` workflow re-runs the reviewer's three
commands on clean x86 and ARM runners on every push, so "works on my machine" was never the
bar.

## Prompts that moved things forward

1. **"how do we know their machine?"**, followed by **"i'm talking about the tester's
   machine"**. This turned the harness design from "works on my Mac" into "assume only
   Docker":
   - `docker info` preflight checks;
   - overridable `HTTP_PORT` and `DOCKER_SOCK` settings;
   - multi-arch images;
   - a CI job that plays the reviewer on both CPU architectures.
2. **"change from go to python"**, then **"use fastapi as opposed to flask"**. A stack
   decision I made, not the AI. The switch exposed a real design question about Python's GIL
   and probe latency; see the second correction below.
3. **"part 4 first"**. Choosing the track myself, the GitLab → GitHub Actions migration,
   because it's the real ongoing project on this team. I then made the gates prove they
   block, instead of just existing.

## Where the AI was wrong or suboptimal, and how it was caught

- **It answered the wrong question.** Asked which Docker runtime k3d uses, it explained the
  setup on *my* Mac (Colima). I corrected it: the machine that matters is the reviewer's,
  which we can't know. The answer that followed shaped the whole harness: depend only on
  the Docker Engine API, and make the socket path configurable.
- **Its first FastAPI version could get healthy pods killed under load.** The CPU work ran
  in FastAPI's thread pool with no limit. Measuring `/healthz` while 8 quotes were in flight
  showed **0.5s**, close to the liveness timeout under heavier load. Kubernetes would have
  restarted healthy pods in the middle of a load test. Fix: limit the work to 2 quotes at a
  time per pod (one Python process only gets about 1 CPU anyway). Re-measured: about 0.1s
  with 40 quotes in flight.
- **Its workflows pinned actions to mutable tags.** The Semgrep gate it had just written
  failed on its own `actions/checkout@v7`-style references (`github-actions-mutable-action-tag`).
  Fix: pin to full commit SHAs and add Dependabot.
- **Its Dockerfile shipped a package manager.** Trivy's first run failed on a HIGH CVE in
  setuptools, which came from pip's bundled code, and pip had no reason to be in the runtime
  image. I removed pip instead of adding the CVE to an ignore list.
- **Smaller mistakes, caught by reviewing diffs and running them:**
  - The first teardown script left the k3d Docker network behind, because the toolbox was
    still attached to it. The next cluster then silently reused that network. Found by
    checking `docker network ls` after teardown.
  - A `set -e` bootstrap function called inside an `if` (where `set -e` is ignored), so
    errors wouldn't have stopped it. Caught in review, before it ever ran.
  - `TROUBLESHOOTING.md` first claimed Part 5's GPU taint had the value "present". Checking
    the brief showed Part 5 specifies no value at all. Corrected.
  - The first architecture diagram was technically right but unreadable: too wide, with
    crossing edges. It was rendered and looked at, then redrawn top-to-bottom.

## What I'd tell a teammate about working this way

The AI is fast at producing plausible infrastructure, and plausible is the dangerous part.
What made this work:
- gates that fail on the AI's own output (Semgrep, Trivy, tests);
- measuring before believing (probe latency, drill error counts);
- a CI job that plays the reviewer from a clean machine.
