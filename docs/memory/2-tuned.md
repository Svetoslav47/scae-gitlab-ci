# Memory: 2-tuned

- Measured: 2026-12-06 17:58 UTC, 300s after GitLab became ready
- Configuration: as configured (`config/gitlab.rb` and `.env`)
- gitlab/gitlab-ce:19.6.2-ce.0, gitlab/gitlab-runner:alpine-v19.6.2
- GitLab container memory cap: 4096 MiB
- Docker host: 7923 MiB RAM; other containers running: none
- Pipeline #79: success

## Memory use (MiB)

| | Idle avg | Idle max | Peak during pipeline |
|---|---:|---:|---:|
| GitLab container | 2212 | 2220 | 2326 |
| Runner container | 21 | 21 | 24 |
| Whole Docker host, used | 2674 | 2686 | 2833 |

## Inside the GitLab container (PSS, idle)

| Component | MiB | Processes |
|---|---:|---:|
| Sidekiq (background jobs) | 988 | 2 |
| Puma (web/API) | 968 | 1 |
| Gitaly (Git storage) | 303 | 2 |
| PostgreSQL | 140 | 23 |
| Workhorse | 54 | 1 |
| gitlab-ctl (container console log) | 23 | 2 |
| nginx | 11 | 3 |
| Redis | 9 | 1 |
| SSH | 5 | 1 |
| other | 1 | 6 |
| runit (supervisors, log writers) | 1 | 19 |
