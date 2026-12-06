# Entry points. Each target is a thin wrapper; the real work is in scripts/ and compose.yaml.

RUNNER_LABEL := com.gitlab.gitlab-runner.managed=true

.PHONY: help up verify verify-restart verify-backup backup restore measure measure-baseline status logs down destroy purge

help: ## Show this list
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  make %-17s %s\n", $$1, $$2}'

up: ## Start everything, register the Runner, push the demo project, run its pipeline
	@scripts/bootstrap.sh

verify: ## Check the definition of done and run a fresh pipeline
	@scripts/verify.sh

verify-restart: ## Same as verify, plus a docker compose down/up persistence test
	@scripts/verify.sh --restart

verify-backup: ## Back up, DELETE all data, restore, and check nothing was lost (asks first)
	@scripts/verify-backup.sh

backup: ## Back up GitLab data, secrets and the Runner registration to backups/
	@scripts/backup.sh

restore: ## Restore the newest backup, or BACKUP=backups/<timestamp> (asks first)
	@scripts/restore.sh $(BACKUP)

measure: ## Measure memory (restarts GitLab, takes ~8 min): make measure LABEL=my-change
	@scripts/measure-memory.sh $(or $(LABEL),$(error set LABEL, e.g. make measure LABEL=my-change))

measure-baseline: ## Measure GitLab with its default memory settings, for comparison (~9 min)
	@scripts/measure-memory.sh --defaults $(or $(LABEL),1-default)

status: ## Show containers and their health
	@docker compose ps

logs: ## Follow logs of all services
	@docker compose logs -f --tail=100

down: ## Stop and remove containers; all data is kept
	@docker compose down

destroy: ## Delete containers AND all data (GitLab, Runner registration, CI caches)
	@printf 'This deletes all GitLab data, the Runner registration and CI caches. Type "destroy" to continue: '; \
	  read answer; [ "$$answer" = destroy ] || { echo "Aborted."; exit 1; }
	docker compose down -v --remove-orphans
	@# Containers and cache volumes created by CI jobs aren't part of the Compose project.
	@ids=$$(docker container ls -aq --filter label=$(RUNNER_LABEL)); [ -z "$$ids" ] || docker container rm -f $$ids
	@ids=$$(docker volume ls -q --filter label=$(RUNNER_LABEL)); [ -z "$$ids" ] || docker volume rm $$ids
	rm -rf .secrets
	@echo "Done. A new root password is generated on the next make up. .env is kept."

purge: destroy ## destroy, then also remove the images this setup pulled (about 6 GB)
	@# The images pinned in compose.yaml, the Runner's helper image, and the CI job images.
	@for image in $$(docker compose config --images) node:26-alpine alpine:3 \
	    $$(docker image ls --format '{{.Repository}}:{{.Tag}}' registry.gitlab.com/gitlab-org/gitlab-runner/gitlab-runner-helper); do \
	  if docker image inspect "$$image" >/dev/null 2>&1; then docker image rm "$$image" >/dev/null && echo "Removed $$image"; fi; \
	done
