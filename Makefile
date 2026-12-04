# Entry points. Each target is a thin wrapper; the real work is in scripts/ and compose.yaml.

RUNNER_LABEL := com.gitlab.gitlab-runner.managed=true

.PHONY: help up verify verify-restart measure status logs down destroy purge

help: ## Show this list
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  make %-15s %s\n", $$1, $$2}'

up: ## Start everything, register the Runner, push the demo project, run its pipeline
	@scripts/bootstrap.sh

verify: ## Check the definition of done and run a fresh pipeline
	@scripts/verify.sh

verify-restart: ## Same as verify, plus a docker compose down/up persistence test
	@scripts/verify.sh --restart

measure: ## Measure memory (restarts GitLab, takes ~8 min): make measure LABEL=my-change
	@scripts/measure-memory.sh $(or $(LABEL),$(error set LABEL, e.g. make measure LABEL=my-change))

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
	-docker container rm -f $$(docker container ls -aq --filter label=$(RUNNER_LABEL)) 2>/dev/null
	-docker volume rm $$(docker volume ls -q --filter label=$(RUNNER_LABEL)) 2>/dev/null
	rm -rf .secrets
	@echo "Done. .env (with the root password) is kept; delete it for a completely fresh start."

purge: destroy ## destroy, then also remove the images this setup pulled (several GB)
	-docker image rm $$(docker image ls -q --filter reference='gitlab/gitlab-ce' --filter reference='gitlab/gitlab-runner') 2>/dev/null
	-docker image rm $$(docker image ls -q --filter reference='registry.gitlab.com/gitlab-org/gitlab-runner/gitlab-runner-helper') 2>/dev/null
	-docker image rm node:26-alpine 2>/dev/null
