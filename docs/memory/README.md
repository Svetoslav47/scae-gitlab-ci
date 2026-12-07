# Memory: tuned for an 8 GB host

The full analysis behind the README's memory section. Back to the [README](../../README.md).

The task: the host has 8 GB of RAM, **shared with other services**. So the goal isn't only "GitLab fits", but also "GitLab and its CI jobs can't take memory the other services need".

## Results

Both measured the same way, by `make measure-baseline` (GitLab's defaults) and `make measure` (tuned), in an 8 GB Ubuntu 24.04 VM (Colima on Apple Silicon) with nothing else running. Each run starts GitLab fresh, waits 5 minutes for it to settle, samples for a minute, then samples again while a pipeline runs. Full reports: [`docs/memory/1-default.md`](1-default.md) and [`docs/memory/2-tuned.md`](2-tuned.md).

| GitLab container | Default settings | Tuned | Change |
|---|---:|---:|---:|
| Idle | 3,514 MiB | 2,212 MiB | **−37%** |
| Peak while a pipeline runs | 3,810 MiB | 2,326 MiB | **−39%** |
| Whole Docker host, idle | 3,869 MiB | 2,674 MiB | **−1.2 GiB** for other services |

Where it went, per component inside the GitLab container (PSS, idle):

| Component | Default | Tuned | What changed |
|---|---:|---:|---|
| Puma (web UI and API) | 1,556 MiB, 3 processes | 968 MiB, 1 process | Master + 2 workers → a single process |
| Prometheus + exporters | 318 MiB | 0 | Turned off |
| PostgreSQL | 290 MiB, 44 processes | 140 MiB, 23 processes | Fewer app processes → fewer database connections |
| Sidekiq (background jobs) | 1,099 MiB | 988 MiB | 20 → 10 threads, metrics server off. Still large, because most of it is the Rails app itself. |
| KAS (Kubernetes agent) | 67 MiB | 0 | Turned off |
| Gitaly (Git storage) | 316 MiB | 303 MiB | jemalloc decay, spawn limits |

To reproduce: `make measure-baseline`, then `make measure LABEL=2-tuned`. The baseline runs GitLab with only [`config/base.rb`](../../config/base.rb), the settings this setup needs to work at all; [`config/gitlab.rb`](../../config/gitlab.rb) is that plus the tuning.

PSS (proportional set size) splits memory shared between processes fairly. With RSS, PostgreSQL's shared buffers would be counted once for each of its processes.

## What was changed, and what it costs

All in [`config/gitlab.rb`](../../config/gitlab.rb), following GitLab's guide for memory-constrained environments:

| Setting | Saves | Cost |
|---|---|---|
| Puma in single mode (`PUMA_WORKER_PROCESSES=0`) | ~590 MiB | Ruby code runs on one CPU core, so the UI is slower under many concurrent users. No zero-downtime restarts. |
| Sidekiq concurrency 20 → 10 | ~110 MiB, and fewer DB connections | Background jobs queue up sooner during bursts. |
| Prometheus and exporters off | ~320 MiB | No built-in metrics. In production, scrape GitLab from an external Prometheus. |
| KAS off | ~70 MiB | No GitLab agent for Kubernetes. |
| jemalloc returns freed memory after 1 s | Lower steady state | Slightly more CPU on allocation. |
| Gitaly: at most 2 Git processes started at once; at most 3 concurrent HTTP pushes and 3 concurrent SSH fetches per repository | Bounded spikes | Bursts of Git traffic wait briefly. |

On a bigger host, raise `PUMA_WORKER_PROCESSES`, `SIDEKIQ_CONCURRENCY` and `GITLAB_MEMORY_LIMIT` in `.env`, then run `make up`.

## Hard limits

Tuning lowers typical use; limits guarantee the maximum. Every piece has a cap, so the worst case can be planned for:

| | Typical | Cap | Set by |
|---|---:|---:|---|
| OS and Docker | ~450 MiB | not capped | – |
| GitLab container | ~2.2–2.3 GiB | **4 GiB** | `GITLAB_MEMORY_LIMIT` |
| Runner container | ~20 MiB | **256 MiB** | `compose.yaml` |
| CI jobs | 0 when idle | **2 × 1 GiB** | `RUNNER_CONCURRENT` × `JOB_MEMORY_LIMIT` |
| **Total** | **~2.6 GiB** | **~6.7 GiB** | |
| **Left for other services** (of 7.7 GiB usable) | **~5.1 GiB** | **~1.0 GiB** | |

Swap is turned off beyond each cap (`memswap_limit`, `--docker-memory-swap`), so a capped process can't push the host into swapping instead. If a container reaches its cap, the kernel kills a process inside that container, never one belonging to another service.

The worst case only happens if GitLab is at its cap while two jobs are at theirs. To give other services more guaranteed room, set `RUNNER_CONCURRENT=1` (frees 1 GiB). Jobs also get `JOB_CPUS=1.5` each, so two jobs can't take all 4 cores.

**Why GitLab's cap is 4 GiB and not 3.** Tuned GitLab never went above 2.4 GiB once running. But its first start on empty volumes peaks at 3.2 GiB, because database setup runs extra Rails processes next to Puma and Sidekiq. Under a 3 GiB cap, a process was OOM-killed during that first start and GitLab never became usable. Under 4 GiB, there were no OOM kills. Measurements: [`docs/memory/first-start.md`](first-start.md).

**Why GitLab has no CPU cap.** Memory is what can't be shared: a host out of memory kills processes. CPU contention only slows things down. A CPU cap would also slow GitLab's start and every reconfigure, which are CPU-heavy, and the CPU caps on CI jobs already keep the bursty part in check. On a host where GitLab must never slow other services down, add `cpus:` in `compose.yaml` and accept slower starts.

## Caveats

- Measured with one user and a tiny demo project. Real use, with more users, bigger repositories and many jobs, needs more, which is why the caps leave headroom.
- Job containers aren't in the measurements: the demo's jobs live 1–2 seconds, shorter than a sample. Their memory is bounded by the per-job cap regardless.
