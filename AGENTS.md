# zeus-go

Load generator (execution plane) of faults-lab. On manteion's command it runs workflow runs, each a supervised k6 subprocess walking a DSL v2 flow at a constant arrival rate, and fires vegeta attacks at single endpoints. All state is in memory. It runs in namespace `faults-lab` on the lab box (`kubernetes-manifests/`), next to a `bootstrap` container that re-creates the `demo-products` dataset and registers manteion's `demo-browse` workflow after any zeus restart (`kubernetes-manifests/bootstrap.sh`).

## Workspace

<!-- Shared by the AGENTS.md of all five faults-lab repos; keep the copies in sync. Last verified 2026-11-18. -->
Five sibling git repos are checked out side by side in one workspace folder, written `faults-lab/` below (the folder itself is not a repo):

- `atropos-go`: Go SDK embedded in each service (faults, cache-box record/replay, OTel), plus the `atroposd` sidecar and the `atropos-agent` node agent.
- `manteion-go`: control plane in Go with Postgres. Holds rules and experiments and runs experiment phases.
- `zeus-go`: load generator. Runs k6 workflows and vegeta attacks when manteion asks.
- `service-beds`: the measured system, a Go port of Google's Online Boutique with atropos embedded.
- `manteion-ui`: React operator console for manteion.

zeus sends load to the bed. Each bed service embeds atropos, and every atropos instance long-polls manteion for its desired state; manteion never pushes rules. manteion calls zeus to start and stop load, and dials instance addresses only to read status and cache-box fidelity. The UI calls manteion's API (and, today, Prometheus directly).

Default checkouts lag by months. Before reading code, run `git worktree list` and `git branch -a --sort=-committerdate` and work in the newest tree. On 2026-11-16 those were: atropos-go `feat/atroposd` in `atropos-go/.claude/worktrees/elated-shannon-771fa0`; manteion-go and service-beds `feat/atropos-daemon` in `worktrees/manteion-atropos-daemon` and `worktrees/service-beds-atropos-daemon`; zeus-go `develop` in its main checkout; manteion-ui `mock-mode` in `manteion-ui/.claude/worktrees/mock-mode`. None of them was merged yet.

The lab is a single-node k3s on a home-LAN box at `10.0.0.250`. Since 2026-11-18 the lab runs there in namespace `faults-lab`: manteion with Postgres, zeus, the lean Go bed (service-beds overlay `demo`), Prometheus and an OTel collector agent, deployed only with service-beds' `scripts/lab-up.sh`. zeus runs in the cluster, not on the owner's Mac; Tempo, Loki and Grafana are not deployed. ssh works as a normal user (`<user>@10.0.0.250`, key auth) with no sudo, and kubectl works for that user. The box also runs the owner's unrelated services; leave everything outside `faults-lab` alone. The UCSC VMs (vm1, vm2, `2262-cse115b-0*.be.ucsc.edu`) are retired, so docs, manifests and scripts that name them describe history. The box is unreachable off that LAN: run `nc -z -G 5 10.0.0.250 22` before any deploy step, and check on the host what is actually deployed.

The cross-repo knowledge base is `faults-lab/docs` (not under git). `research/` is still valid background. `ONBOARDING-TLDR.md`, `STATUS-2026-08-19.md`, `design/DESIGN-CALLS-cachebox-2026-07-30.md` and the generated `api/` pages predate the pull-based desired-state protocol and the new host; read them as history.

Remote: `github` (github.com/microfaults, public).

## Commands

These mirror `.github/workflows/ci.yml` and the `Makefile`.

```bash
gofmt -l .                      # CI fails if this prints anything
go vet ./...
go build ./...                  # also: make build
go test ./...                   # also: make test
go test -race -count=1 ./...    # CI's race job
make openapi                    # regenerate docs/swagger.{yaml,json}
make openapi-check              # regenerate, then fail on a diff (CI gate)
./scripts/smoke.sh              # wire-contract smoke test against a running zeus (ZEUS=http://127.0.0.1:8080 by default)
go run ./cmd/zeus               # listens on :8080 (ZEUS_ADDR); real runs need k6 0.55 or newer on PATH
```

- CI is GitHub Actions on Blacksmith runners. `.github/workflows/checks.yml` holds the jobs: `verify` (which also runs `scripts/test-next-version.sh`), `race`, `openapi` and `image` (a build of the `Dockerfile` that pushes nothing, skipped for pull requests from forks). `ci.yml` runs them on arm64 for every pull request and every push to `develop`. `ci-x64.yml` runs them on x64 only for a pull request labelled `ci:x64` or when started by hand.
- `release.yml` runs on every push to `main`: the checks, then a linux/amd64 image pushed to `ghcr.io/microfaults/zeus-go`, then a `vX.Y.Z` tag and GitHub release. The merged pull request's labels pick the bump: none is a minor, `release:major` a major, `release:patch` a patch, `release:skip` no release. The workflow owns the version tags.
- The module targets Go 1.27 (`go 1.27.3` in `go.mod`; CI installs the version `go.mod` names and the Dockerfile builder uses a `golang:1.27` image). `make openapi` needs `swag` v2.0.0-rc6 (`go install github.com/swaggo/swag/v2/cmd/swag@v2.0.0-rc6`), built with Go 1.27 so its parser accepts the 1.27 standard library, and python3 with PyYAML.
- Every handler needs full swag annotations (`docs/openapi-conventions.md`); CI fails when the committed spec is stale.
- `scripts/smoke.sh`'s examples point at the retired VM IPs; pass `ZEUS` and `TARGET` explicitly.

## Where the code misleads

- `GET /api/v1/runs/{id}/events` publishes `run.state` on every status change and `stats.snapshot` every 2 s while the run is in flight, plus the final one, with a `: heartbeat` comment every 10 s. `step.ok`, `step.drop` and `iteration.done` are never emitted, and `Last-Event-ID` is ignored.
- Run stats are live: the launcher streams k6's JSON output (`--out json=<named pipe>`, `internal/run/k6stream.go`) into `stats.LiveRun`, which feeds the per-run `zeus_*` series and an interim snapshot (`"final": false`). The final snapshot comes from `--summary-export` (`"source": "k6_summary"`); a stopped or failed run keeps the stream totals instead (`"source": "k6_stream"`).
- Runs are never evicted (`run.Store.Delete` has no caller), so run records, snapshots and `run_id`-labelled series grow until zeus restarts.
- A k6 threshold breach (exit 99, which includes the engine's `dropped_iterations == 0` guard) is a `completed` run with reason `thresholds breached`, not `failed`. Nothing downstream gates on dropped iterations: manteion's verdict does not check them, and nobody re-runs a phase because of them.
- `requests_dropped` in the stats is k6's dropped iterations (load the executor could not deliver), not failed requests. HTTP failures are `requests_sent - requests_ok`; manteion `feat/atropos-daemon` stores that as a phase's `error_count` and keeps `requests_dropped` only in `raw_metrics`.
- Restarting zeus forgets every run, attack and dataset. A pre-restart run then answers 404, and manteion fails its phase on the next poll ("zeus no longer knows run ..."). A pre-restart attack answers 404 too, but manteion's poller treats that as transient, so a phase driven only by attacks hangs for at least 30 minutes. A dataset manteion falls back to by id is gone too.
- A dataset created with `ttl_s: 0` is kept 24 hours, not forever (`internal/api/dataset_handler.go`). Dataset existence is checked at run create only when the workflow declares a `data_schema`.
- `POST /workflows/{id}/runs` answers 202 with `run_id`; the run document from `GET /runs/{id}` names the same field `id`.
- `RunStats.variant_distribution` and the attack result's `service` are never filled.
- Nothing calls `service-beds/scripts/reset-online-boutique-state.sh` between phases, whatever older docs say.
- `GET /api/v1/metrics` (`zeus_*`) is not scraped by the lab's Prometheus.
- The README's "Deploy" section (k6 0.49 image, a container on VM2) is stale: the `Dockerfile` copies k6 from `grafana/k6:0.55.2`, and the engine assets need 0.55 or newer. `kubernetes-manifests/zeus.yaml` names the bare image `zeus`; `service-beds/scripts/lab-up.sh` sets the tag when it builds and deploys, and is the only way to deploy these manifests (a direct `kubectl apply -k` deploys an untagged image that cannot be pulled). The builder stage cross-compiles, and the lab build stages a `vendor/` tree (git-ignored) so the image build fetches no modules.
- `docs/api-contract.md` was revised with the live-stats work but has been wrong before (`ttl_s: 0` among others). The code is authoritative.

## Conventions

- Runs must stay open-loop (`constant-arrival-rate`): the same workflow, dataset, rate and duration must produce the same offered load whatever atropos is doing in the target, because cross-phase latency deltas depend on it.
- Use `internal/id` for new ids, never ad-hoc UUIDs. Never add `meta_trace_id` as a Prometheus label.
- New k6 engine features ship with a fixture under `k6/flows/_example/`.
- Commits use conventional-commit subjects with a scope (`fix(run): ...`); one commit per request, files staged by name. PR titles use `[zeus-go] <Title>`. The owner manages branches and merges, so do not push or open pull or merge requests unless asked; when asked to push, use `github`.
- `docs/` describes current reality only. Brainstorming specs and implementation plans stay local under `docs/superpowers/`, which is not gitignored here: do not commit them.

## Read these

- `README.md`: how a run works, HTTP surface, environment (except its Deploy section).
- `docs/workflow-dsl-v2.md`: the DSL v2 node set, scoping and variants.
- `docs/openapi-conventions.md`: required swag annotations per handler.
