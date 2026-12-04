# Memory: 1-default

- Measured: 2026-12-04 15:03 UTC, 300s after GitLab became ready
- GitLab 19.6.2-ce.0, Runner v19.6.2
- Docker host: 7923 MiB RAM
- Pipeline #133: success

## Memory use (MiB)

| | Idle avg | Idle max | Peak during pipeline |
|---|---:|---:|---:|
| GitLab container | 3599 | 3614 | 3838 |
| Runner container | 19 | 19 | 23 |
| Whole Docker host, used | 3972 | 3991 | 4263 |

## Inside the GitLab container (PSS, idle)

| Component | MiB | Processes |
|---|---:|---:|
| Puma (web/API) | 1630 | 7 |
| Sidekiq (background jobs) | 1022 | 5 |
| Gitaly (Git storage) | 321 | 5 |
| PostgreSQL | 317 | 48 |
| Prometheus | 286 | 5 |
| Monitoring exporters | 113 | 9 |
| KAS (Kubernetes agent) | 68 | 4 |
| Workhorse | 59 | 4 |
| other | 26 | 22 |
| nginx | 10 | 6 |
| Redis | 9 | 2 |
| SSH | 5 | 4 |
