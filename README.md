# zeus-go

<p align="center">
  <img src="docs/assets/zeus.png" alt="The Go gopher dressed as Zeus, holding a lightning bolt" width="220">
</p>

zeus is the load generator of faults-lab, the execution plane that does what the control plane
(manteion) tells it to. It runs workflow runs: each run is one supervised [k6](https://k6.io)
subprocess that walks a DSL v2 flow at a constant arrival rate. It also fires
[vegeta](https://github.com/tsenart/vegeta) attacks at single endpoints, alongside any runs in
flight.

All state is in memory. Workflows, runs, datasets, attacks and stats live as long as the process
and are gone after a restart.

## Build, run and test

The module targets Go 1.27 (`go 1.27.3` in `go.mod`).

```bash
go build ./...                # or: make build
go vet ./...
go test ./...                 # or: make test
go test -race -count=1 ./...
go run ./cmd/zeus             # listens on :8080; real runs need k6 0.55+ on PATH
./scripts/smoke.sh            # wire-contract smoke test against a running zeus
```

The tests need no k6: they point `ZEUS_K6_BIN` at a shell-script stand-in from `internal/k6fake`.
Live stats rely on a named pipe, so they work on Unix only. On other platforms a run still executes
and finalizes from the summary export.

`scripts/smoke.sh` registers a workflow and fires a two-second attack. It reads `ZEUS` (default
`http://127.0.0.1:8080`) and `TARGET` (default: zeus's own status endpoint).

`make openapi` regenerates the spec, and `make openapi-check` regenerates it and fails if the
committed files differ. Both need `swag` v2.0.0-rc6
(`go install github.com/swaggo/swag/v2/cmd/swag@v2.0.0-rc6`) and python3 with PyYAML. Every handler
needs full swag annotations; see [`docs/openapi-conventions.md`](docs/openapi-conventions.md).

## Where it sits

zeus is one of the five faults-lab repositories. `manteion-go`, the control plane, calls zeus over
HTTP to start and stop load, and zeus sends that load to `service-beds`, the measured system. zeus
never talks to atropos. Its only link to it is the W3C Baggage it attaches to every request (see
[The k6 engine](#the-k6-engine)).

## How a run works

1. The caller registers a DSL v2 workflow with `POST /api/v1/workflows`, body
   `{"workflow": {...}, "overwrite": false}`. zeus keys its store on the document's own `id` and
   mints one only if the document has none, so a caller can keep its own id. A document that fails
   validation is refused with 400.
2. `POST /api/v1/workflows/{id}/runs` creates the run and answers 202 with `run_id`, `status`,
   `meta_trace_id`, `k6_job_name` and `started_at`. The request carries the per-run settings,
   chiefly `rate_rps`, `vus`, `duration_s`, `persona` and a dataset; `docs/swagger.yaml` lists
   every field. The run document served by `GET /api/v1/runs/{run_id}` names the same id `id`.
3. zeus stages the workflow document at `$ZEUS_K6_DIR/flows/zeus-runs/<run_id>.json` and starts
   `k6 run runner.js` in `ZEUS_K6_DIR`, passing the flow, persona, rate, VUs, duration, base URL,
   dataset endpoint and correlation ids as `-e` variables.
4. The run moves through `starting`, `validating`, `running`, `completing` and `completed`. The
   other terminal states are `failed`, `stopped` (set by `DELETE /api/v1/runs/{run_id}`, which
   kills k6) and `rejected`. A run is `rejected` at create, with a 422, when its dataset does not
   satisfy the workflow's `data_schema`; no k6 process is started for it.
5. While k6 runs, its JSON output (`--out json=<named pipe>`) streams every metric sample to zeus.
   zeus aggregates on the fly into running totals and a fixed-size latency sketch, and keeps no
   sample. Every 2 seconds the totals become an interim snapshot (`"final": false`,
   `"source": "k6_stream"`), served by `GET /api/v1/runs/{run_id}/stats` and published as a
   `stats.snapshot` event. The same stream feeds the per-run Prometheus series on
   `GET /api/v1/metrics`.
6. When k6 runs the load to the end, zeus parses its `--summary-export` into the final snapshot
   (`"final": true`, `"source": "k6_summary"`). For a stopped or failed run the final snapshot is
   the stream totals gathered up to the end (`"source": "k6_stream"`); a killed k6 writes no
   summary. Stream percentiles are approximate, within about 1%.
7. k6 exit code 99 means a threshold was crossed, and that includes the engine's built-in
   `dropped_iterations == 0` guard. zeus still marks the run `completed`, records the reason
   `thresholds breached` and keeps the stats, because a degraded target is the measurement and
   judging load quality is the caller's job. Any other nonzero exit is `failed`, with the tail of
   k6's output as the reason.
8. A supervision deadline keeps a wedged k6 from holding a run in `running`: `duration_s` plus 60
   seconds, or 30 minutes when the request gave no duration. Past it, zeus kills k6 and marks the
   run `failed` with reason `run deadline exceeded`.

After a restart, `GET /api/v1/runs/{run_id}` for an earlier run answers 404. A poller has to treat
that as terminal, not transient.

Runs are never evicted while the process lives. Run records, snapshots and the `run_id`-labelled
metric series accumulate until zeus restarts.

### Run events

`GET /api/v1/runs/{run_id}/events` is a Server-Sent Events stream with two event types:

- `run.state`, data `{run_id, status, detail}`, on every status change.
- `stats.snapshot`, the same document as `/stats`, every 2 seconds while the run is in flight and
  once more with the final numbers.

On connect the stream first sends the run's current `run.state` and its latest snapshot, if there
is one. A `: heartbeat` comment goes out every 10 seconds. The stream closes once the run is
terminal. Events carry no id and `Last-Event-ID` is ignored, so a subscriber always starts at the
live edge.

### Run stats

A snapshot carries the run's request counters and its p50, p95 and p99 latencies; the schema is
in `docs/swagger.yaml`. Durations and latencies are integers in nanoseconds. Three fields need
explaining.

`requests_dropped` is k6's dropped iterations, meaning load the executor could not deliver. It does
not count failed requests; HTTP failures are `requests_sent - requests_ok`. `active_vus` is filled
on interim snapshots only, and `variant_distribution` is always null.

Before k6 has started, `/stats` answers 200 with `{"run_id": ..., "status": "no stats available
yet"}`. The final snapshot can trail the terminal status by a moment, so poll until `final` is
true.

## The k6 engine

`k6/runner.js` and `k6/scripts/lib/` execute tree-structured DSL v2 flows. The node types are
`sequence`, `parallel`, `request`, `delay`, `optional`, `repeat` and `if`;
[`docs/workflow-dsl-v2.md`](docs/workflow-dsl-v2.md) defines them, along with extract scoping and
variant semantics.

Load is open-loop. The engine uses k6's `constant-arrival-rate` executor, so the offered rate stays
the same whatever the target is doing, and a service made faster by an experiment cannot inflate
load on the rest of the mesh. The rate is `rate_rps` from the run request. Without it the engine
falls back to `vus` times the flow's `estimated_rps_per_vu`. `vus` sizes the pre-allocated VU pool,
and k6 may grow it to four times that.

Personas (`k6/personas/`: `cautious`, `balanced`, `aggressive`) set the probabilities that gate
`optional` branches. The default is `cautious`.

Every request carries W3C Baggage with `meta-trace-id` (the id zeus returned at run create) and
`atropos.workflow` (the workflow label, which defaults to the workflow name). Attacks carry the
same two entries when their config sets them.

k6 0.55 or newer is required. The engine scripts use optional chaining and nullish coalescing,
which older k6 releases fail to parse.

## Datasets

A dataset is a named set of pools, each a list of rows. Create the shell with
`POST /api/v1/datasets` (`name`, `source`, `ttl_s`), then push rows to
`POST /api/v1/datasets/{id}/upload` as NDJSON, one `{"pool": "<name>", "rows": [...]}` object per
line. `ttl_s: 0` means the 24-hour default, not forever.

A run binds a dataset with `dataset_id`, or sends a small one inline as `dataset_inline` (at most
1 MiB, kept for one hour). When the workflow declares a `data_schema`, zeus validates the dataset
against it at run create; `POST /api/v1/workflows/{id}/validate` runs the same check ahead of time.
A workflow without a `data_schema` skips the check, and then zeus does not even confirm that the
dataset exists.

k6 fetches the data once, in its setup stage, from `GET /api/v1/datasets/{id}/content`, which
returns a flat `{"<pool>": [rows]}` map.

`cmd/gen-dataset` generates a synthetic Online Boutique dataset (the product catalog plus generated
users). `-users N` sets the user count; `-format ndjson` (the default) writes the upload format and
`-format json` a plain k6 data file.

## HTTP surface

Everything is under `/api/v1`. The OpenAPI spec, generated from handler annotations into
`docs/swagger.yaml` and `docs/swagger.json`, lists every endpoint and schema.

| Resource | Root | What a caller does there |
|---|---|---|
| Workflows | `/workflows` | Register and validate DSL v2 documents |
| Runs | `/workflows/{id}/runs`, `/runs/{run_id}` | Start, stop and inspect runs; follow `/events` (SSE) and `/stats` |
| Datasets | `/datasets` | Create a dataset, upload NDJSON rows; k6 reads `/content` |
| Attacks | `/attacks` | Start and stop vegeta attacks, read their results |
| Ops | `/status`, `/metrics` | Status and Prometheus series (`zeus_*`); `/healthz` and `/readyz` are also served at the root |

An attack needs `target.url`, `rate` and `duration_s`. It can also randomize a header or a query
parameter per request (`dedup_bypass`) to get past idempotency deduplication in the target.

[`docs/api-contract.md`](docs/api-contract.md) describes the contract in prose; where it and the
code disagree, the code is authoritative.

## Configuration

| Variable | Default | Purpose |
|---|---|---|
| `ZEUS_ADDR` | `:8080` | Listen address |
| `ZEUS_SELF_URL` | `http://localhost` + `ZEUS_ADDR` | Base URL the k6 subprocess uses to fetch dataset content from zeus |
| `ZEUS_K6_BIN` | `k6` | k6 binary |
| `ZEUS_K6_DIR` | `./k6` | k6 assets root (`runner.js`, `scripts/`, `personas/`, `flows/`). zeus writes staged run documents under `flows/zeus-runs/`, so it must be writable |

Per-run settings arrive in the run-create request and reach k6 as `-e` variables. zeus does not
read them from its own environment.

## Continuous integration and releases

The workflows run on [Blacksmith](https://www.blacksmith.sh) runners. `checks.yml` holds the jobs:
`verify` (gofmt, `go vet`, `go build`, `go test`), `race` (`go test -race`), `openapi`
(`make openapi-check`) and `image`, which builds the `Dockerfile` and pushes nothing. `image` is
skipped for pull requests from forks because it writes to a shared layer cache.

| Workflow | Runs on | Runners |
|---|---|---|
| `ci.yml` | every pull request, every push to `develop` | arm64 |
| `ci-x64.yml` | pull requests labelled `ci:x64`, or started by hand | x64 |
| `release.yml` | every push to `main` | arm64 checks, x64 image |

`release.yml` turns each merge to `main` into a release. It runs the checks, pushes a linux/amd64
image to `ghcr.io/microfaults/zeus-go` tagged with the version and `latest`, then creates the
`vX.Y.Z` tag and a GitHub release with generated notes. The merged pull request's labels pick the
version:

| Label | Bump | Example |
|---|---|---|
| none | minor | `v0.3.1` to `v0.4.0` |
| `release:major` | major | `v0.3.1` to `v1.0.0` |
| `release:patch` | patch | `v0.3.1` to `v0.3.2` |
| `release:skip` | no release | |

Actions are pinned by commit. Dependabot proposes updates to them, to the Go modules and to the
`Dockerfile` base images, as pull requests against `develop`.

## Deploy

The `Dockerfile` builds `zeus` and `gen-dataset`, copies the k6 binary from `grafana/k6:0.55.2`,
and adds the `k6/` assets with `ZEUS_K6_DIR=/k6`, so the image needs nothing else to execute runs.
The builder stage cross-compiles for the target platform. `docker-compose.yml` builds that image
and publishes port 8080 for a local container.

The lab runs zeus in a single-node k3s cluster, namespace `faults-lab`, from the manifests in
`kubernetes-manifests/`: one Deployment with strategy `Recreate` (state is in memory, so two
replicas must never run at once) and a Service on port 8080. The manifests name the bare image
`zeus`. They are deployed only through `scripts/lab-up.sh` in `service-beds`, which builds the
image and sets its tag. A direct `kubectl apply -k kubernetes-manifests` deploys an untagged image
that cannot be pulled, after `Recreate` has already stopped the running pod.

The pod has a second container, `bootstrap`, running `kubernetes-manifests/bootstrap.sh` from the
same image. Every 30 seconds it makes sure zeus holds a `demo-products` dataset with rows in it and
that manteion has a `demo-browse` workflow, which restores both after a zeus restart.

## Layout

```
cmd/zeus/              entry point and wiring
cmd/gen-dataset/       synthetic dataset generator
internal/api/          HTTP handlers and routing
internal/run/          run store, state machine, k6 launcher, sample stream reader
internal/stats/        Prometheus registry, live aggregation, run snapshots
internal/sse/          per-run event broker
internal/workflow/     DSL v2 store and validation
internal/dataset/      TTL dataset store, NDJSON ingest, schema validation
internal/attacker/     vegeta attack manager
internal/dedup/        idempotency-bypass request mutators
internal/trace/        baggage helpers
internal/id/           random hex ids
internal/k6fake/       stand-in k6 executable for tests
k6/                    runner.js, engine scripts, flows, personas
kubernetes-manifests/  Deployment, Service, bootstrap script
docs/                  DSL reference, API contract, OpenAPI spec, assets
scripts/               smoke test, OpenAPI post-processor, release version arithmetic
```

## Documentation

| Doc | What it covers |
|---|---|
| [`docs/workflow-dsl-v2.md`](docs/workflow-dsl-v2.md) | The DSL v2 schema: node types, extract scoping, variant semantics and the `data_schema` handshake with datasets |
| [`docs/api-contract.md`](docs/api-contract.md) | The contract with manteion in prose, including the run lifecycle state machine |
| [`docs/swagger.yaml`](docs/swagger.yaml) | The generated OpenAPI spec, with every route and schema (`docs/swagger.json` is the same spec) |
| [`docs/openapi-conventions.md`](docs/openapi-conventions.md) | How handlers are annotated for `swag`, and the pinned toolchain |
| [`docs/examples/deathstarbench-social-network.md`](docs/examples/deathstarbench-social-network.md) | A worked DSL v2 workflow against DeathStarBench's Social Network, with parallel fan-out and weighted body variants |
| [`docs/cleanup-legacy-k6.md`](docs/cleanup-legacy-k6.md) | The handoff spec for the move from the old k6 scripts to DSL v2. Read it as history |

## Status and roadmap

The workflow engine, run lifecycle, live stats, dataset store and vegeta attacks described above are
in use in the lab. These gaps are open:

- Nothing is persisted. A restart forgets every workflow, run, dataset and attack, and the lab's
  `bootstrap` container restores only the demo dataset and workflow.
- Runs are never evicted, so run records, snapshots and the `run_id`-labelled Prometheus series
  grow until zeus restarts.
- `variant_distribution` in run stats and `service` in attack results are never filled.
- Attacks emit no metrics on how well `dedup_bypass` worked, such as unique keys or collisions.
- Live stats need a named pipe, so they are Unix only.
- `k6/scripts/lib/personas.js` is left over from the old engine. Nothing imports it.

## Licence and attribution

A research project of the UCSC Faults Lab, documented as the execution plane in Part II of the
master's project report *Safe Evolution and Interventional Fault Attribution in Microservice
Meshes* (2026). Licensed under the [Apache License 2.0](LICENSE).
