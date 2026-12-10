# Part 4 — GitLab CI → GitHub Actions migration notes

- **Legacy pipeline:** [`ci/legacy.gitlab-ci.yml`](ci/legacy.gitlab-ci.yml), kept for reference with the AWS keys redacted.
- **Migrated pipeline:** [`.github/workflows/ci.yml`](.github/workflows/ci.yml).

```
test ─┐
      ├─> image: build → Trivy gate → multi-arch push to GHCR (git SHA tag) → cosign sign
sast ─┘                                  └─> deploy: commit the new tag to the Helm chart → ArgoCD syncs
```

I migrated what each job was meant to do, not its literal script. The service is now the
Python quote-api from Part 1, so `npm test` became `pytest`, but the rule stays the same:
tests must pass.

## What changed and why

| Legacy | Migrated | Why |
|--------|----------|-----|
| AWS access keys hardcoded in `variables:` | Removed. Nothing in this pipeline needs AWS. If it did: GitHub OIDC → `aws-actions/configure-aws-credentials` with `role-to-assume` | Keys in a repo are leaked keys: every clone, fork and CI log has them. OIDC gives a token that lasts ~1h and is scoped to one repo, branch or environment, with nothing to rotate. |
| `sonar_check` with `allow_failure: true` | `sast`: Semgrep with `--error`, needed by `image` | A scan that can't fail is decoration. Any finding now stops the build, the push and the deploy. |
| `npm test \|\| echo "tests flaky, continuing"` | `pytest`, exit code respected | A flaky test gets fixed or quarantined in the code where a reviewer can see it, not hidden by the pipeline. |
| `only: master` on every job | Push to `main` builds and deploys. Pull requests run tests, SAST, image build and Trivy, with no push or deploy | Problems are caught before merge, not after. PRs get no registry or repo write access. |
| `node:16`, `docker:20.10`, `bitnami/kubectl:1.24`, `sonar-scanner-cli:4.6` | Pinned current versions. Third-party actions pinned to full commit SHAs. Dependabot (`.github/dependabot.yml`) keeps them current | All four were end-of-life. Tags can be moved to point at different code, as in the tj-actions/changed-files and trivy-action compromises, while a SHA is fixed. |
| Docker-in-Docker service | Buildx on the runner, with the GitHub Actions build cache | DinD needs a privileged container and has no layer cache. Buildx also builds amd64 and arm64 in one go, since reviewers may be on Apple Silicon. |
| `docker login -p "$CI_REGISTRY_PASSWORD"` | `docker/login-action` with the job's `GITHUB_TOKEN`, permission `packages: write` on that job only | `-p` puts the password on the command line. `GITHUB_TOKEN` is short-lived and scoped to this repo, with no long-lived registry password. |
| `:latest` only | Tagged with the full git SHA and the short SHA. `latest` is a convenience tag added on `main` only, and nothing deploys it | `:latest` can't be traced to a commit or rolled back. Deploying `:latest` again even does nothing, see below. |
| `kubectl set image ...:latest` with a kubeconfig stored in a CI variable, `when: manual` | `deploy` commits the new SHA into `charts/quote-api/values.yaml`, and ArgoCD pulls it | Two bugs: setting the same `:latest` value doesn't change the pod spec, so nothing rolls out. And a cluster-admin kubeconfig lived in CI. With GitOps, CI has no cluster credentials, every deploy is a commit you can `git revert`, and ArgoCD self-heals drift. |
| No permissions model | `permissions: {}` at the top. Each job asks only for what it needs | GitLab jobs had everything. Here a compromised test step can't push images or write to the repo. |
| (none) | **Bonus:** Trivy gates on fixable HIGH/CRITICAL **before** the push. cosign keyless signature on the pushed image | Only a clean image reaches the registry, and the signature proves it came from this workflow. |

The legacy `when: manual` on deploy was a real control: a person approved production
changes. For a real production target, I'd keep that control as a GitHub **Environment**
`production` with required reviewers and a `main`-only branch policy, attached to the job
that promotes to production. Here the target is the local k3d cluster, so `deploy` is
automatic.

## The gates are real: they failed on my own code first

- **Semgrep, first run:** it failed on my own workflows. Every action was pinned to a tag
  (`actions/checkout@v7`), and the `github-actions-mutable-action-tag` rule blocked it. Fix:
  pin every action to a full commit SHA, with the version in a comment so Dependabot can bump it.
- **Trivy, first run:** it failed on HIGH CVE-2025-47273, from setuptools 70.3.0. The app
  doesn't use setuptools: Trivy found it in the dependency list that pip ships inside itself,
  and pip was in the runtime image. Fix: remove pip from the runtime image, since a running
  service doesn't need a package manager. I didn't add the CVE to an ignore list.
- **Deliberate failure:** the `gate-demo` branch, never merged, plants a command injection
  (`subprocess.run(f"ping -c1 {host}", shell=True)`).
  [That run](https://github.com/fznx-io/elsa-assignment/actions/runs/48477914046) shows
  `sast: failure` from `subprocess-shell-true`, then `image: skipped` and `deploy: skipped`.
- **Trivy blocked a real update:** within minutes of enabling Dependabot, it proposed
  `python:3.15.0-slim`. That image carried 12 fixable HIGH OS CVEs (apt, libc).
  [Trivy failed the PR](https://github.com/fznx-io/elsa-assignment/actions/runs/48477496646),
  so the image was never pushed. Dependabot now proposes only patch updates for the Python
  base image. A new Python minor version is a deliberate change.

### Handling a finding

Fix it. If it's a genuine false positive, suppress that one line with
`# nosemgrep: <rule-id> -- <reason>`, which a reviewer sees in the PR diff. The rule never
gets switched off for the whole repo. Trivy exceptions work the same way: a `.trivyignore`
entry with the CVE, a reason and an expiry date, reviewed like code.

Why Semgrep over SonarQube or SonarCloud: there's no server to run in the compose harness
and no token to manage. It runs the same way on a laptop and in CI
(`docker run semgrep/semgrep semgrep scan --error ...`). Its SARIF output goes to the repo's
Security tab, so findings show up inline on PRs.

## Migrating the GitLab CI variables and secrets of a real project

1. **Inventory.** Export every variable with its scope: instance, group, project and
   environment, using the GitLab API (`GET /projects/:id/variables`, `GET /groups/:id/variables`).
   Record each variable's `protected`, `masked` and `environment_scope` flags. The flags
   decide where it goes in GitHub.
2. **Remove what doesn't need to be a secret anymore.** This step matters most.
   - Cloud keys (`AWS_ACCESS_KEY_ID` and similar) → OIDC federation. One IAM role per
     environment, with a trust policy pinned to the token's `sub` claim, e.g.
     `repo:org/quote-api:environment:production`.
   - Registry passwords → `GITHUB_TOKEN` (GHCR), or OIDC to ECR.
   - `KUBECONFIG_CONTENT` → GitOps (ArgoCD pulls). If a push deploy is unavoidable, use the
     OIDC role mapped to a narrow EKS access entry.
3. **Map what remains:**
   - non-secret configuration → `vars` at org, repo or environment level;
   - secrets → `secrets`;
   - GitLab `protected` + `environment_scope` → **environment** secrets on a protected
     environment, with required reviewers and a branch policy;
   - group-level variables → **org** secrets limited to selected repositories.

   Everything stored as a GitHub secret is masked in logs automatically.
4. **Move them without them touching disk or chat.** Script GitLab API → `gh secret set NAME
   --env production --body -` through a pipe. No `.env` files, no pasting into tickets.
5. **Rotate after cutover.** Every secret that lived in GitLab was readable by its
   maintainers and pipelines, so it gets a new value in GitHub. GitLab's copy is revoked once
   the GitHub pipeline has been green for a while.
6. **Treat committed credentials as an incident, not a migration task.** The hardcoded AWS
   keys in the legacy file are AWS's documentation examples, but real ones would mean:
   - deactivate the key immediately;
   - review CloudTrail for its use;
   - remove it from Git history only after it's dead (rewriting history doesn't un-leak it);
   - turn on secret scanning and push protection for the GitHub org, so it can't happen again.

## Verifying the signature

```bash
cosign verify ghcr.io/fznx-io/quote-api:<git-sha> \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity-regexp '^https://github.com/fznx-io/elsa-assignment/.github/workflows/ci.yml@refs/heads/main$'
```
