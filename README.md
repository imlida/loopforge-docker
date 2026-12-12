# LoopForge (Docker + supervisord)

[LoopForge](https://github.com/Tencent/LoopForge) built from source at a
pinned release, in one image with supervisord keeping the platform alive,
next to MySQL 8.4. LOOP runs and conversations work in Docker sandboxes that
the platform starts on the host's Docker; the default sandbox is this image
again, as with upstream's own installation.

Verified on arm64 Linux (rootless Docker 29); the workflow builds and tests it
on amd64 and arm64, including upstream's API tests with LOOP runs in Docker
sandboxes.

## Quick start

```bash
git clone https://github.com/imlida/loopforge-docker.git ~/git/loopforge-docker
cd ~/git/loopforge-docker
./deploy.sh
```

Then open <http://localhost:8090> and create your account: **the first
account becomes the administrator**, so do it before anyone else can reach
the address. The guide on the home page walks through adding a model key,
connecting a repository and choosing a LOOP.

[`deploy.sh`](deploy.sh) checks Docker, writes `.env` (this installation's
secrets and the data directory; lines that are there are never changed),
pulls the images, finds the Docker socket the sandboxes need, starts MySQL and
the platform, waits until the starter catalog is installed, fetches the agent
browser image and prints the address. Run it again to update.

| Command | What it does |
|---|---|
| `./deploy.sh` | Pull the images, then start or update the installation |
| `./deploy.sh --build` | Build this checkout instead of pulling the platform image |
| `./deploy.sh --no-pull` | Use the images that are already on this machine |
| `./deploy.sh --no-browser` | Skip fetching the browser image (450 MB); fetched on first use instead |
| `./smoke-test.sh` | Check a running installation; changes nothing ([Smoke test](#smoke-test)) |
| `./smoke-test.sh --full` | Also kill and restart it; test instances and CI only |
| `./e2e-test.sh` | Upstream's API tests, LOOP runs included; **new, empty installations only** ([End-to-end test](#end-to-end-test)) |

Needs Docker with Compose v2: OrbStack or Docker Desktop on macOS, Docker
Engine (rootful or rootless) on Linux. About 8 GB of disk for the images.

## What runs where

```
Docker host
├─ loopforge             this image: tini → supervisord ─┬─ loopforge-server → agentflow  :8080 (host :8090)
│                                                        └─ loopforge-seed (once per start)
├─ loopforge-mysql       mysql:8.4, volume loopforge-mysql
├─ agentflow-…           sandboxes, started by the platform through the Docker socket:
│                        this image with its entrypoint replaced, on the network `loopforge`,
│                        with workspace directories of LOOPFORGE_DATA_DIR bind-mounted
└─ agentflow-…-browser   agent browser next to a sandbox (ghcr.io/tencent/loopforge:browser-<version>)
```

| In the image | |
|---|---|
| `agentflow` | the platform: API, web UI, scheduler, LOOP engine |
| `agentflow-runner-*`, `agentflow-gate-mcp-*` | helpers the platform copies into sandboxes (linux, darwin × amd64, arm64) |
| `agentflow-mcp`, `loopforge-account` | MCP bridge; account command (see [Accounts](#accounts)) |
| `codex`, `codebuddy`, `dsh`, `wecom-cli` | agent CLIs, the versions upstream pins; Claude Code installs on first use, as upstream intends |
| node 22, git, gh, python3, ripgrep, build tools, docker CLI | what sandboxes and the platform use (upstream's runtime image) |
| `tini`, `supervisord`, MariaDB's `mysql` client | ours: supervision, and the client for migrations and seeding |
| `loopforge-start`, `loopforge-server`, `loopforge-seed`, `loopforge-mysql` | ours, see below |

- **`loopforge-start`** (the command): checks the required settings, fills
  defaults for a plain `docker run`, checks the Docker setup (socket, the
  data directory bind, sandbox image, network) and execs supervisord.
- **`loopforge-server`** (supervisord program `loopforge`): waits for MySQL,
  applies the migrations upstream's compose runs before every platform start,
  then becomes `agentflow`. supervisord restarts it if it exits.
- **`loopforge-seed`** (one-shot program): once the platform is ready, runs
  upstream's `install-schema-extensions.sh` (generated columns the run
  details need, the starter LOOPs, the welcome project, upstream's rewrites of
  built-in LOOPs). It runs once per image and database, so a restart does not
  bring back catalog entries you deleted, and an upgrade gets the new ones.
- **`loopforge-mysql`**: a MySQL shell with the platform's own connection,
  `docker exec -it loopforge loopforge-mysql`.

## How it differs from upstream's installation

Upstream's `./start.sh` pulls `ghcr.io/tencent/loopforge` and drives the
installation from the host. This repository builds the same image from the
same tag and moves the host-side steps into the container:

| Upstream (`./start.sh`) | Here |
|---|---|
| image `ghcr.io/tencent/loopforge:<version>`, agentflow as entrypoint | `aigood/loopforge`, built from the release tag; supervisord keeps agentflow running |
| `artifact-migration` container before each platform start | `loopforge-server` applies the same files (the list is read from upstream's `compose.yaml` at build time) |
| `install-schema-extensions.sh` from the host after install and `./start.sh pull` | `loopforge-seed` runs the same, unmodified script in the container |
| `.env` from `scripts/configure.sh` | `.env` from `deploy.sh`, same variables |
| project-prefixed volumes `loopforge_mysql-data`, `loopforge_platform-data` | pinned `loopforge-mysql`, `loopforge-data` |
| service `platform`, network `loopforge_default` | service and container `loopforge`, network `loopforge` |

The image doubles as the sandbox image, so it carries no platform `ENV`,
`VOLUME` or `HEALTHCHECK`: those would end up in every sandbox. Settings live
in `docker-compose.yml`, the health check too.

## Configuration

Settings go into `.env` next to `docker-compose.yml`. Every variable of
upstream's `compose.yaml` works the same way here; upstream's
[deployment guide](https://github.com/Tencent/LoopForge/blob/main/docs/deployment.md)
describes them. The ones you are most likely to touch:

| Variable | Default | |
|---|---|---|
| `LOOPFORGE_DATA_DIR` | `~/loopforge-data` | Workspaces, the CLIs' home and installed CLIs, conversations. A host directory, mounted at the same path (see [Sandboxes](#sandboxes-and-the-docker-socket)) |
| `AGENTFLOW_HTTP_PORT` | `8090` | Port on the host |
| `LOOPFORGE_BIND` | `0.0.0.0` | Address on the host; `127.0.0.1` behind a reverse proxy on the same host |
| `AGENTFLOW_PUBLIC_URL` | | The address users open, for links in chat Bots and notifications |
| `AGENTFLOW_ALLOW_SIGNUP` | `true` | Set `false` once your team is in, on anything reachable from untrusted networks |
| `AGENTFLOW_SECURE_COOKIES` | `false` | `true` behind HTTPS |
| `TZ` | host's zone | Logs and `date`. Cron schedules are always Asia/Shanghai (upstream) |
| `LOOPFORGE_IMAGE` | `aigood/loopforge:latest` | Platform and default sandbox image |
| `LOOPFORGE_NAME` | `loopforge` | Names of the containers, volumes and network ([test instance](#a-test-instance-next-to-the-live-one)) |
| `LOOPFORGE_DOCKER_SOCKET` | `/var/run/docker.sock` | Written by `deploy.sh` for rootless Docker |
| `LOOPFORGE_SEED` | `1` | `0` skips the starter catalog (a database you manage yourself) |
| `AGENTFLOW_DRAIN_TIMEOUT` | `60s` | How long a stop waits for running agent turns |

Generated once by `deploy.sh`, and to be kept with your backups:
`LOOPFORGE_DB_PASSWORD`, `LOOPFORGE_DB_ROOT_PASSWORD`,
`AGENTFLOW_SESSION_SECRET`, `AGENTFLOW_CREDENTIAL_KEYS` (seals chat Bot
secrets) and `AGENTFLOW_PROJECT_CREDENTIAL_KEY` (seals project credentials).
A database restored without its `.env` cannot be opened, and stored
credentials cannot be read without the keys that sealed them.

Changes to `docker-compose.yml` that only one machine needs (more mounts, a
published MySQL port) belong in `docker-compose.override.yml`, which Compose
merges in and git ignores. After changing either file or `.env`, run
`./deploy.sh` (or `docker compose up -d`).

## Sandboxes and the Docker socket

The platform starts sandboxes as sibling containers on the host's Docker,
through `/var/run/docker.sock` mounted into its container. Three things have
to hold; `loopforge-start` checks them at every start and warns in the log,
`smoke-test.sh` checks them too:

- **The socket leads to the Docker that runs the platform.** The mount
  source is a path as the daemon sees it: `/var/run/docker.sock` for Docker
  Desktop, OrbStack, Colima and rootful Docker, `$XDG_RUNTIME_DIR/docker.sock`
  for rootless Docker. `deploy.sh` tries both with a throwaway container and
  writes the one that works to `.env`.
- **`LOOPFORGE_DATA_DIR` has the same path inside and outside.** Sandboxes
  bind-mount workspace directories by path, and the daemon resolves those
  paths on the host. On macOS keep it under your home directory, which
  Docker Desktop and OrbStack share with their VM.
- **Sandboxes reach the platform back** over the network `loopforge`, at
  `http://loopforge:8080`.

Access to the Docker socket is root on the host. Like upstream's
installation, this is for a trusted team on its own machine, not for
isolating untrusted users from each other.

## Accounts

The first account becomes the administrator. Further accounts: self sign-up
while `AGENTFLOW_ALLOW_SIGNUP=true`, or **Platform administration → Member
accounts** (平台管理 → 成员账号). Without a browser, create an account or
reset its password (read from stdin, so it stays out of the process list):

```bash
read -r -s -p 'Password: ' pw; echo
printf '%s\n' "$pw" | docker exec -i loopforge loopforge-account -user alice   # -admin to grant administration
unset pw
docker exec loopforge loopforge-account -user alice -disable                   # or -enable
```

## Data and backups

| Where | What |
|---|---|
| volume `loopforge-mysql` | everything in the database: accounts, projects, LOOPs, runs, credentials (sealed) |
| `LOOPFORGE_DATA_DIR` | workspaces, `home/` (the CLIs' state), `cli/` (installed CLIs), conversations |
| volume `loopforge-data` | assistant and clarification sessions, the seed marker |
| `.env` | the secrets above |

`docker compose down` keeps all of it; `docker compose down -v` deletes both
volumes. A database dump while everything runs:

```bash
docker exec loopforge-mysql sh -c 'MYSQL_PWD="$MYSQL_PASSWORD" exec mysqldump --single-transaction --quick \
  --no-tablespaces --set-gtid-purged=OFF --hex-blob -u loopforge loopforge' > loopforge-$(date +%F).sql
```

## Upgrading

```bash
git pull && ./deploy.sh
```

A new image recreates the platform container. On a new LoopForge version the
container applies upstream's pre-start migrations, the platform migrates its
schema at startup, and `loopforge-seed` installs the new catalog extensions.
Read upstream's [CHANGELOG](https://github.com/Tencent/LoopForge/blob/main/CHANGELOG.md)
for the version first, and take a dump before upgrading.

The platform shows administrators a link when upstream publishes a newer
release (`LOOPFORGE_RELEASE_CHECK=0` hides it). This image follows upstream
releases; until it does, the link is ahead of `./deploy.sh`.

## Bump the LoopForge version

For maintainers of this repository:

1. Set `ARG LOOPFORGE_VERSION` in the [Dockerfile](Dockerfile).
2. Compare upstream's runtime stage with ours: the pinned CLI versions
   (`codex`, `dsh`, `wecom-cli`, `CODEBUDDY_PACKAGE`), the Python build, the
   Go and Node base images. Ours mirrors it line by line.
3. `docker build .` stops with *"Upstream … is not the one this Dockerfile
   was written against"* when upstream's `Dockerfile`, `compose.yaml` or
   `start.sh` changed. Read the diff
   (`git diff v<old> v<new> -- Dockerfile compose.yaml start.sh` in a clone
   of upstream), port what applies here (new services or variables, new
   migrations or upgrade steps), then put the printed sum into the matching
   `UPSTREAM_*_SHA256` build arg.
4. `./deploy.sh --build`, `./smoke-test.sh --full`, and `./e2e-test.sh` on a
   [test instance](#a-test-instance-next-to-the-live-one).
5. Push. The workflow tests both architectures and publishes
   `aigood/loopforge:latest`, `:<version>` and `:sha-<commit>`.

A branch or commit instead of a release:
`docker build --build-arg LOOPFORGE_REF=main --build-arg LOOPFORGE_BROWSER_RELEASE_IMAGE= -t loopforge:try .`
(the empty browser image makes the platform build the browser from the
code it was built with).

## Smoke test

```bash
./smoke-test.sh            # read-only, safe on a live installation
./smoke-test.sh --full     # also kills the platform, restarts and SIGKILLs the container
```

It checks that the platform is ready and supervised, the starter catalog is
installed, MySQL uses utf8mb4 and a UTC clock (the platform stores times as
UTC), the Chinese catalog text is stored as UTF-8, the Docker socket leads to
the right daemon, the data directory is a same-path bind, a sandbox-style
container sees the workspace files and reaches the platform, upstream's
sandbox runtime checks pass, and the CLIs run. It ends with
`N passed, 0 failed, K skipped`.

## End-to-end test

```bash
./e2e-test.sh
```

Runs upstream's API tests at the commit the image was built from, in a
throwaway container on the sandbox network: LOOP runs with script nodes,
approval gates, retries, pauses, cancellation, child LOOPs and parallel
branches, each in a Docker sandbox of this image. No model key is needed.
`LOOPFORGE_E2E_DOCKER=1 ./e2e-test.sh api/56-sandbox-preview.test.mjs` adds a
sandbox with its own Dockerfile. **It signs up the first account itself, so
it refuses to run on an installation that has one**: use a fresh test
instance.

## A test instance next to the live one

Every name in `docker-compose.yml` follows `LOOPFORGE_NAME`, so a copy of the
checkout with its own `.env` is a separate installation:

```bash
mkdir -p ~/test/loopforge-try
git -C ~/git/loopforge-docker ls-files -co --exclude-standard -z \
  | (cd ~/git/loopforge-docker && xargs -0 tar cf -) | tar xf - -C ~/test/loopforge-try
cd ~/test/loopforge-try
cat > .env <<EOF
LOOPFORGE_NAME=loopforge-try
LOOPFORGE_IMAGE=loopforge:try
AGENTFLOW_HTTP_PORT=8091
LOOPFORGE_DATA_DIR=$HOME/loopforge-try-data
EOF
./deploy.sh --build --no-browser && ./smoke-test.sh --full && ./e2e-test.sh
docker compose down -v && docker image rm loopforge:try   # in the copy only
```

## Operations

```bash
docker compose logs -f loopforge                       # platform log
docker exec loopforge supervisorctl status             # loopforge RUNNING, loopforge-seed EXITED
docker exec loopforge supervisorctl restart loopforge  # restart the platform only
docker exec -it loopforge loopforge-mysql              # SQL shell
docker exec loopforge loopforge-seed --force           # install the starter catalog again
docker exec loopforge cat /run/loopforge/seed-status   # what the last seeding did
```

## Notes

- The image is about 4.4 GB unpacked, mostly upstream's runtime (Node, the
  agent CLIs, build tools), because it is also the sandbox image.
- The health check calls `/api/health` every 30 seconds, and the platform
  logs every request, so the log has a line for each.
- The MySQL client in the image is MariaDB's (Debian bookworm ships no
  MySQL 8.4 client); it works with MySQL 8.4's default authentication.
- MySQL keeps UTC on purpose: do not give the `mysql` service a `TZ`.
