# Memory: 2-tuned

- Measured: 2026-12-04 15:15 UTC, 300s after GitLab became ready
- GitLab 19.6.2-ce.0, Runner v19.6.2
- Docker host: 7923 MiB RAM
- Pipeline #137: success

## Memory use (MiB)

| | Idle avg | Idle max | Peak during pipeline |
|---|---:|---:|---:|
| GitLab container | 2210 | 2215 | 2400 |
| Runner container | 19 | 19 | 22 |
| Whole Docker host, used | 3483\* | 3821\* | 3848\* |

\* Includes about 0.9 GB from two unrelated containers (`bg-mongo`, `bg-vm`) that were started on the same host during this run. The GitLab and Runner rows are per container and unaffected.

## Inside the GitLab container (PSS, idle)

| Component | MiB | Processes |
|---|---:|---:|
| Sidekiq (background jobs) | 987 | 5 |
| Puma (web/API) | 975 | 5 |
| Gitaly (Git storage) | 303 | 5 |
| PostgreSQL | 155 | 27 |
| Workhorse | 56 | 4 |
| other | 27 | 20 |
| nginx | 10 | 6 |
| Redis | 9 | 2 |
| SSH | 5 | 4 |
| Monitoring exporters | 0 | 2 |
| Prometheus | 0 | 1 |
| KAS (Kubernetes agent) | 0 | 1 |
