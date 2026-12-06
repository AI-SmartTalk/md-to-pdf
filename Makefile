dcrust=$$( [ -f /.dockerenv ] && echo "" || echo "docker compose exec rust")
dcpandoc=$$( [ -f /.dockerenv ] && echo "" || echo "docker compose exec pandoc")

.PHONY: it
it: fmt target/debug ## Perform common targets

.PHONY: help
help: ## Displays this list of targets with descriptions
	@grep -E '^[a-zA-Z0-9_-]+:.*?## .*$$' $(firstword $(MAKEFILE_LIST)) | sort | awk 'BEGIN {FS = ":.*?## "}; {printf "\033[32m%-30s\033[0m %s\n", $$1, $$2}'

.PHONY: dev
dev: dc-build up target/debug serve ## Build, compile and serve in dev mode (hot reload)

.PHONY: prod
prod: .env ## Build and run the production image
	docker compose -f docker-compose.prod.yml build --pull
	docker compose -f docker-compose.prod.yml up -d

# Le compose de production refuse de démarrer sans API_KEY : autant expliquer
# pourquoi ici plutôt que de laisser une erreur de substitution de variable.
.env:
	@echo "Aucun .env : copiez .env.example puis renseignez API_KEY."
	@echo "  cp .env.example .env && sed -i '' \"s|^API_KEY=.*|API_KEY=\$$(openssl rand -hex 32)|\" .env"
	@exit 1

.PHONY: watchdog-status
watchdog-status: ## Show the health watchdog state (production host)
	systemctl status md-to-pdf-watchdog.timer --no-pager || true
	journalctl -u md-to-pdf-watchdog.service --since today --no-pager | tail -20 || true

.PHONY: prod-down
prod-down: ## Stop the production container
	docker compose -f docker-compose.prod.yml down

.PHONY: setup
setup: dc-build cargo-deps ## Set up the local environment

.PHONY: dc-build
dc-build: ## Build the local dev image
	docker compose build --pull

.PHONY: up
up: ## Bring up the containers
	[ -f /.dockerenv ] || docker compose up --detach

.PHONY: cargo-deps
cargo-deps: up ## Reinstall cargo dependencies
	${dcrust} cargo update

target/debug: up src ## Compile
	${dcrust} cargo build

.PHONY: rust
rust: up ## Enter an interactive shell into the rust container
	${dcrust} bash

.PHONY: pandoc
pandoc: up ## Enter an interactive shell into the pandoc container
	${dcpandoc} bash

.PHONY: serve
serve: up target/debug ## Serve the compiled application
	${dcpandoc} target/debug/md-to-pdf

.PHONY: fmt
fmt: up ## Format the rust code
	${dcrust} cargo fmt

.PHONY: check
check: up ## Type-check and lint the rust code
	${dcrust} cargo check
	${dcrust} cargo clippy -- -D warnings

.PHONY: test
test: ## Issue a dummy request against the API
	./test.sh

.PHONY: test-api
test-api: ## Run the full API integration suite against a running server
	./test_api.sh

.PHONY: logs
logs: ## Show dev logs
	docker compose logs -f

.PHONY: logs-prod
logs-prod: ## Show production logs
	docker compose -f docker-compose.prod.yml logs -f

.PHONY: down
down: ## Stop dev containers
	docker compose down

# ---------------------------------------------------------------------------
# Livrer : le merge ne déploie rien ; le tag vX.Y.Z posé ici déclenche deploy.yml.
#   make release (patch) · make release-minor · make release-major
# ---------------------------------------------------------------------------
RELEASE_BRANCH := master
RELEASE_WORKFLOW := deploy.yml

.PHONY: release release-patch release-minor release-major
release: release-patch ## Livre : tag vX.Y.Z patch → déploiement (release-minor, release-major)

release-patch release-minor release-major: release-%:
	@BUMP=$*; MAIN=$(RELEASE_BRANCH); \
	command -v gh >/dev/null 2>&1 || { echo "✗ gh CLI requis (brew install gh)."; exit 1; }; \
	echo "→ Fetch tags & branches…"; \
	git fetch --prune --tags --quiet origin || { echo "✗ git fetch a échoué."; exit 1; }; \
	if [ -n "$$(git status --porcelain)" ]; then \
		echo "✗ Working tree non propre — commit/stash d'abord."; exit 1; \
	fi; \
	BRANCH=$$(git rev-parse --abbrev-ref HEAD); \
	if [ "$$BRANCH" != "$$MAIN" ]; then \
		echo "✗ Tu es sur '$$BRANCH'. Une release se tag depuis $$MAIN."; exit 1; \
	fi; \
	if [ "$$(git rev-parse @)" != "$$(git rev-parse origin/$$MAIN)" ]; then \
		echo "✗ $$MAIN local ≠ origin/$$MAIN — pull/push d'abord (la release refuse les tags hors $$MAIN)."; exit 1; \
	fi; \
	LAST=$$(git tag --list 'v[0-9]*' --sort=-v:refname | head -n1); \
	if [ -z "$$LAST" ]; then BASE=0.0.0; LAST_LABEL="(aucun)"; RANGE=HEAD; else BASE=$${LAST#v}; LAST_LABEL=$$LAST; RANGE="$$LAST..HEAD"; fi; \
	MAJOR=$$(echo $$BASE | cut -d. -f1); MINOR=$$(echo $$BASE | cut -d. -f2); PATCH=$$(echo $$BASE | cut -d. -f3); \
	case "$$BUMP" in \
		major) MAJOR=$$((MAJOR+1)); MINOR=0; PATCH=0;; \
		minor) MINOR=$$((MINOR+1)); PATCH=0;; \
		patch) PATCH=$$((PATCH+1));; \
		*) echo "✗ Usage : make release[-minor|-major]"; exit 1;; \
	esac; \
	NEW="v$$MAJOR.$$MINOR.$$PATCH"; \
	if git rev-parse -q --verify "refs/tags/$$NEW" >/dev/null; then echo "✗ Le tag $$NEW existe déjà en local."; exit 1; fi; \
	if git ls-remote --tags --exit-code origin "refs/tags/$$NEW" >/dev/null 2>&1; then echo "✗ Le tag $$NEW existe déjà sur origin."; exit 1; fi; \
	COUNT=$$(git log --no-merges --oneline $$RANGE | wc -l | tr -d ' '); \
	if [ "$$COUNT" = "0" ]; then echo "✗ Aucun commit depuis $$LAST_LABEL — rien à livrer."; exit 1; fi; \
	echo ""; echo "  $$LAST_LABEL → $$NEW   ($$BUMP, $$COUNT commits)"; echo ""; \
	git --no-pager log --no-merges --max-count=30 --pretty='    %s' $$RANGE; \
	TOTAL=$$(git rev-list --no-merges --count $$RANGE); if [ "$$TOTAL" -gt 30 ]; then echo "    … et $$((TOTAL-30)) commits plus anciens (liste complète : git log --oneline $$RANGE)"; fi; echo ""; \
	printf "→ Créer et pousser le tag %s ? Cela DÉCLENCHE LE DÉPLOIEMENT DE md-to-pdf EN PRODUCTION. [y/N] " "$$NEW"; \
	read ANS; \
	case "$$ANS" in y|Y|yes|YES) ;; *) echo "Annulé."; exit 1;; esac; \
	git tag -a "$$NEW" -m "Release $$NEW"; \
	if ! git push --no-verify origin "$$NEW"; then \
		echo "✗ Push du tag $$NEW échoué — rollback du tag local."; git tag -d "$$NEW" >/dev/null; exit 1; \
	fi; \
	echo "✓ $$NEW poussé → $(RELEASE_WORKFLOW)."; \
	sleep 8; \
	RUN=$$(gh run list --workflow "$(RELEASE_WORKFLOW)" --branch "$$NEW" --limit 1 --json databaseId -q '.[].databaseId'); \
	if [ -n "$$RUN" ]; then gh run watch "$$RUN" --exit-status; else echo "  Suivre : gh run list --workflow $(RELEASE_WORKFLOW)"; fi
