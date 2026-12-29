# Makefile

ENV_FILE = .env
DC       = docker compose --env-file $(ENV_FILE)
NGINX    = services/nginx/compose.yml

# Reads one var out of .env. Targeted on purpose: `include .env` would let make
# interpret $ and # inside secrets.
env-var = $(shell grep -E '^$(1)=' $(ENV_FILE) | tail -1 | cut -d= -f2- | tr -d '\42\47')

APPS_DIR   = $(call env-var,APPS_DIR)
DOMAIN     = $(call env-var,DOMAIN)
ACME_EMAIL = $(call env-var,ACME_EMAIL)
WILDCARD   = *.$(DOMAIN)

# Shared exposure network, declared `external: true` by every stack. Backends
# stay on their own stack's internal network.
.PHONY: network
network:
	@docker network inspect dnet >/dev/null 2>&1 || docker network create dnet

# nginx goes up last, down first. Order is cosmetic — the real robustness comes
# from the resolver + variable proxy_pass in nginx.conf.
.PHONY: up
up: network
	@for dir in services/*; do \
		[ "$$dir" = "services/nginx" ] && continue; \
		echo ">>> Starting $$dir"; \
		$(DC) -f "$${dir}/compose.yml" up -d; \
	done
	@echo ">>> Starting services/nginx"
	@$(DC) -f $(NGINX) up -d

.PHONY: down
down:
	@echo ">>> Stopping services/nginx"
	@$(DC) -f $(NGINX) down --remove-orphans
	@for dir in services/*; do \
		[ "$$dir" = "services/nginx" ] && continue; \
		echo ">>> Stopping $$dir"; \
		$(DC) --profile "*" -f "$${dir}/compose.yml" down --remove-orphans; \
	done

.PHONY: update
update: network
	@for dir in services/*; do \
		[ "$$dir" = "services/nginx" ] && continue; \
		echo ">>> Updating $$dir"; \
		$(DC) --profile "*" -f "$${dir}/compose.yml" pull --ignore-buildable; \
		$(DC) -f "$${dir}/compose.yml" up -d --build; \
	done
	@echo ">>> Updating services/nginx"
	@$(DC) -f $(NGINX) pull
	@$(DC) -f $(NGINX) up -d

.PHONY: cameras-on
cameras-on: network
	@$(DC) --profile cameras -f services/frigate/compose.yml up -d

.PHONY: cameras-off
cameras-off:
	@$(DC) --profile cameras -f services/frigate/compose.yml stop

.PHONY: backup
backup:
	@scripts/backup.sh

.PHONY: nginx-reload
nginx-reload:
	@$(DC) -f $(NGINX) exec nginx sh -c 'nginx -t && nginx -s reload'

# --- Wildcard cert (acme.sh + Cloudflare DNS-01) ---
# Idempotent and deliberately not a dependency of `up`: issuing hits the
# Cloudflare API. On a fresh machine: `make certs && make up`. Needs CF_Token.
.PHONY: check-acme-env
check-acme-env:
	@[ -n "$(DOMAIN)" ]     || { echo "DOMAIN missing from $(ENV_FILE)"; exit 1; }
	@[ -n "$(ACME_EMAIL)" ] || { echo "ACME_EMAIL missing from $(ENV_FILE)"; exit 1; }
	@[ -n "$(APPS_DIR)" ]   || { echo "APPS_DIR missing from $(ENV_FILE)"; exit 1; }

.PHONY: certs
certs: network check-acme-env
	@echo ">>> Registering ACME account ($(ACME_EMAIL)) if needed"
	@$(DC) -f $(NGINX) run --rm acme \
		--register-account --server letsencrypt -m $(ACME_EMAIL) || true
	@echo ">>> Issuing $(WILDCARD) via Cloudflare DNS-01"
	@$(DC) -f $(NGINX) run --rm acme \
		--issue --server letsencrypt --dns dns_cf -d '$(WILDCARD)' --keylength ec-256; \
		rc=$$?; if [ $$rc -ne 0 ] && [ $$rc -ne 2 ]; then exit $$rc; fi
	@$(MAKE) certs-install

.PHONY: certs-force
certs-force: network check-acme-env
	@$(DC) -f $(NGINX) run --rm acme \
		--issue --force --server letsencrypt --dns dns_cf -d '$(WILDCARD)' --keylength ec-256
	@$(MAKE) certs-install

.PHONY: certs-install
certs-install:
	@echo ">>> Installing cert into $(APPS_DIR)/nginx/certs"
	@$(DC) -f $(NGINX) run --rm acme \
		--install-cert -d '$(WILDCARD)' --ecc \
		--key-file /certs/privkey.pem \
		--fullchain-file /certs/fullchain.pem

.PHONY: certs-info
certs-info:
	@openssl x509 -in "$(APPS_DIR)/nginx/certs/fullchain.pem" \
		-noout -subject -ext subjectAltName -dates

# --- FileFlows native agent (macOS, VideoToolbox HW encode) ---
# The FileFlows *server* runs in Docker (services/media). This agent runs natively
# on macOS so it can use VideoToolbox hardware encoding, which Docker/Linux can't
# reach. The container mounts media at the same host paths, so agent and server see
# identical paths and need no path mapping. Agent and server versions must match.
FF_SERVER_URL   ?= http://127.0.0.1:9960
FF_AGENT_BASE   ?= $(HOME)/Library/Application Support/FileFlowsAgent
FF_AGENT_CONFIG  = $(FF_AGENT_BASE)/Data/agent.config

.PHONY: fileflows-agent-install
fileflows-agent-install:
	@brew install fileflows/tap/fileflows-agent
	@$(MAKE) fileflows-agent-configure
	@echo ">>> Done. Start with: make fileflows-agent-up"

.PHONY: fileflows-agent-configure
fileflows-agent-configure:
	@mkdir -p "$(FF_AGENT_BASE)/Data"
	@echo ">>> Writing $(FF_AGENT_CONFIG) (server $(FF_SERVER_URL))"
	@umask 077; printf '{"ServerUrl": "%s", "AccessToken": "%s", "HostName": "%s"}\n' \
		"$(FF_SERVER_URL)" "$(call env-var,FF_ACCESS_TOKEN)" "$$(hostname)" > "$(FF_AGENT_CONFIG)"

# IMPORTANT (macOS): a launchd agent is denied access to external volumes by default,
# so if media lives on an external volume (e.g. /Volumes/server) the agent will fail to
# read files until you grant Full Disk Access to the dotnet runtime it runs:
# System Settings > Privacy & Security > Full Disk Access > add
# /opt/homebrew/opt/dotnet@10/libexec/dotnet (or run `fileflows-agent` from Terminal, which
# inherits Terminal's granted access, to test first).
.PHONY: fileflows-agent-up
fileflows-agent-up:
	@brew services start fileflows/tap/fileflows-agent

.PHONY: fileflows-agent-down
fileflows-agent-down:
	@brew services stop fileflows/tap/fileflows-agent

.PHONY: fileflows-agent-restart
fileflows-agent-restart:
	@brew services restart fileflows/tap/fileflows-agent

.PHONY: fileflows-agent-status
fileflows-agent-status:
	@brew services info fileflows/tap/fileflows-agent

.PHONY: fileflows-agent-logs
fileflows-agent-logs:
	@tail -f "$(FF_AGENT_BASE)/Logs/"*.log 2>/dev/null || echo ">>> No logs yet at $(FF_AGENT_BASE)/Logs"

.PHONY: fileflows-agent-uninstall
fileflows-agent-uninstall:
	@brew services stop fileflows/tap/fileflows-agent 2>/dev/null || true
	@brew uninstall fileflows-agent 2>/dev/null || true
	@echo ">>> fileflows-agent removed. Data kept at $(FF_AGENT_BASE) (delete manually if desired)."
