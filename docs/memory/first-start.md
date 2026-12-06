# Memory: GitLab's first start

Why `GITLAB_MEMORY_LIMIT` is 4 GiB although tuned GitLab runs at about 2.2 GiB: the very first
start, on empty volumes, needs more. It creates and migrates the database and seeds it, with
extra Rails processes running next to Puma and Sidekiq.

- Measured: 2026-12-06, in the same 8 GB VM as the other reports, with nothing else running
- Method: `make destroy`, set the cap in `.env`, then `make up` from nothing, with the tuned
  settings. GitLab's container memory was sampled every 2 s with `docker stats`, which
  excludes reclaimable page cache. OOM kills were counted from the container's cgroup
  (`oom_kill` in `/sys/fs/cgroup/memory.events`).

| Cap | Peak memory | OOM kills | Result |
|---|---:|---:|---|
| 4 GiB (configured) | 3,236 MiB | 0 | `make up` succeeded; GitLab ready in 200 s |
| 3 GiB | 3,067 MiB, at the cap | 1 | `make up` failed: GitLab kept answering HTTP 502 |

At 3 GiB, the kernel killed a GitLab process during setup, and GitLab never became usable.
At 4 GiB, the peak stays about 840 MiB under the cap. Once running, tuned GitLab uses
2.2–2.3 GiB ([2-tuned.md](2-tuned.md)), so the rest of the 4 GiB is headroom for real use.
