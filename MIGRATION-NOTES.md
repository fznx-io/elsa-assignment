# Part 4 — GitLab CI → GitHub Actions migration notes

- **Before:** [`ci/legacy.gitlab-ci.yml`](ci/legacy.gitlab-ci.yml) (kept for reference, AWS keys redacted)
- **After:** [`.github/workflows/ci.yml`](.github/workflows/ci.yml)

## In short

- **Every gate now blocks.** A failing test, a code-scan finding or a vulnerable image stops
  the pipeline. Nothing is allowed to fail.
- **No long-lived credentials.** No AWS keys, no registry password, no kubeconfig in CI.
- **Images are traceable.** Each image is tagged with the git SHA, scanned before it's
  pushed, and signed.
- **CI never touches the cluster.** It commits the new image tag to Git, and ArgoCD deploys
  it.

I migrated what each job was *meant* to do, not its script. The service is now the Python
app from Part 1, so `npm test` became `pytest`, but the rule is unchanged: tests must pass.

## The new pipeline

```
test ──┐
       ├──> image ──> deploy
sast ──┘
```

| Job | What it does | Runs on PRs? |
|---|---|---|
| `test` | `pytest` | yes |
| `sast` | Semgrep code scan. Any finding fails it | yes |
| `image` | build → Trivy scan → push amd64 + arm64 to GHCR → cosign sign | build and scan only |
| `deploy` | commit the new SHA to `charts/quote-api/values.yaml`. ArgoCD syncs it | no |

## What changed, and why

### Credentials

| Before | Now | Why |
|---|---|---|
| AWS keys written in the file | Removed. If AWS were needed: GitHub OIDC → IAM role | A key in a repo is a leaked key. OIDC tokens last ~1h, with nothing to rotate |
| `docker login -p $PASSWORD` | `GITHUB_TOKEN`, with `packages: write` on the `image` job only | No stored password, and nothing on the command line |
| Kubeconfig stored in a CI variable | None. ArgoCD pulls from Git | CI can't touch the cluster even if compromised |
| Every job can do everything | `permissions: {}`. Each job asks for what it needs | A compromised test step can't push images |

### Quality gates

| Before | Now | Why |
|---|---|---|
| Sonar with `allow_failure: true` | Semgrep with `--error`. `image` waits for it | A scan that can't fail is decoration |
| `npm test \|\| echo "flaky"` | `pytest`, and its exit code counts | Fix or quarantine flaky tests in code, where reviewers see them |
| `only: master` | PRs run tests, scans and the image build. Only `main` pushes and deploys | Catch problems before merge, not after |
| — | **Bonus:** Trivy blocks fixable HIGH/CRITICAL **before** the push | Only clean images reach the registry |

### Build and images

| Before | Now | Why |
|---|---|---|
| Docker-in-Docker | Buildx on the runner, with a build cache | No privileged container. Faster. One build covers amd64 and arm64 |
| `:latest` only | Full and short git SHA. `latest` exists but nothing deploys it | Every image traces to a commit and can be rolled back |
| EOL images: `node:16`, `docker:20.10`, `kubectl:1.24` | Current versions, pinned | All three were past end of life |
| Actions referenced by tag | Pinned to commit SHAs, kept current by Dependabot | Tags can be repointed to malicious code (tj-actions, trivy-action) |
| — | **Bonus:** cosign keyless signature | Proves the image came from this workflow |

### Deploy

| Before | Now | Why |
|---|---|---|
| `kubectl set image ...:latest` | Commit the new SHA tag to the chart. ArgoCD syncs | Setting the same `:latest` again changes nothing, so it never rolled out |
| `when: manual` | Automatic here (local cluster) | See below |

The manual step was a real control: a person approved production. For a real production
target I'd keep it as a GitHub **Environment** `production` with required reviewers,
allowing only `main` to deploy.

## Proof the gates block

All four gates failed for real, three of them on my own code:

| Gate | What it caught | Fix |
|---|---|---|
| Semgrep | My workflows used tags like `actions/checkout@v7` | Pinned every action to a commit SHA |
| Trivy | HIGH CVE-2025-47273, from setuptools code bundled inside pip, which was in the runtime image | Removed pip from the runtime image. No ignore-list entry |
| Semgrep | A planted command injection on the `gate-demo` branch, never merged | [Run](https://github.com/fznx-io/elsa-assignment/actions/runs/48477914046): `sast` failed, so `image` and `deploy` were skipped |
| Trivy | Dependabot's `python:3.15.0-slim` bump: 12 fixable HIGH OS CVEs | [Run](https://github.com/fznx-io/elsa-assignment/actions/runs/48477496646): never pushed. Dependabot is now patch-only for Python |

**When a gate fires:** fix it. For a genuine false positive, suppress that one line with
`# nosemgrep: <rule-id> -- <reason>`, or add a `.trivyignore` entry with a reason and an
expiry date. Either way the reviewer sees it in the PR. Never turn a rule off repo-wide.

**Why Semgrep, not SonarQube:** no server to run and no token to manage. It runs the same
way locally and in CI, and its findings show up in the repo's Security tab and on PRs.

## Migrating GitLab variables and secrets on a real project

1. **Inventory.** Export every variable through the GitLab API, at project, group and
   instance level. Record its `protected`, `masked` and `environment_scope` flags; they
   decide where it goes.
2. **Get rid of what you can.** This step matters most.
   - Cloud keys → OIDC, with one IAM role per environment, trusted only for
     `repo:org/quote-api:environment:production`.
   - Registry passwords → `GITHUB_TOKEN`, or OIDC to ECR.
   - Kubeconfigs → GitOps.
3. **Map the rest:**

   | GitLab | GitHub |
   |---|---|
   | plain variable | `vars` (repo, org or environment) |
   | masked variable | `secrets` |
   | protected + environment scope | environment secret, with reviewers and a branch rule |
   | group variable | org secret, limited to selected repos |

4. **Copy without touching disk.** Script GitLab API → `gh secret set NAME --env production --body -`.
   No `.env` files, no pasting into chat.
5. **Rotate after cutover.** Everything that lived in GitLab gets a new value. Revoke the
   old ones once GitHub has been green for a while.
6. **Treat a committed credential as an incident.** The legacy keys are AWS documentation
   examples, but for real ones:
   - deactivate the key;
   - check CloudTrail for its use;
   - only then clean Git history;
   - turn on secret scanning and push protection.

## Verify an image signature

```bash
cosign verify ghcr.io/fznx-io/quote-api:<git-sha> \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity-regexp '^https://github.com/fznx-io/elsa-assignment/.github/workflows/ci.yml@refs/heads/main$'
```
