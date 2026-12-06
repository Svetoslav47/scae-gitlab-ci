# Memory: 1-default

- Measured: 2026-12-06 17:49 UTC, 300s after GitLab became ready
- Configuration: GitLab's default memory settings (`config/base.rb` only, via `scripts/defaults.compose.yaml`)
- gitlab/gitlab-ce:19.6.2-ce.0, gitlab/gitlab-runner:alpine-v19.6.2
- GitLab container memory cap: 6144 MiB
- Docker host: 7923 MiB RAM; other containers running: none
- Pipeline #46: success

## Memory use (MiB)

| | Idle avg | Idle max | Peak during pipeline |
|---|---:|---:|---:|
| GitLab container | 3514 | 3539 | 3810 |
| Runner container | 21 | 21 | 24 |
| Whole Docker host, used | 3869 | 3892 | 4250 |

## Inside the GitLab container (PSS, idle)

| Component | MiB | Processes |
|---|---:|---:|
| Puma (web/API) | 1556 | 3 |
| Sidekiq (background jobs) | 1099 | 3 |
| Gitaly (Git storage) | 316 | 2 |
| PostgreSQL | 290 | 44 |
| Prometheus | 269 | 2 |
| KAS (Kubernetes agent) | 67 | 1 |
| Workhorse | 58 | 1 |
| Monitoring exporters | 49 | 2 |
| other | 34 | 7 |
| gitlab-ctl (container console log) | 22 | 2 |
| nginx | 11 | 3 |
| Redis | 9 | 1 |
| SSH | 5 | 1 |
| runit (supervisors, log writers) | 2 | 31 |
