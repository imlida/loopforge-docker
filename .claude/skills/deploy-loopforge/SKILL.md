---
name: deploy-loopforge
description: Deploy, update, verify or repair the LoopForge platform (Tencent/LoopForge) from the loopforge-docker repository with one command. Use this whenever the user wants to deploy, install, set up, start, update, upgrade, redeploy, back up or health-check LoopForge in Docker, in any wording, including "一键部署 LoopForge", "部署 loopforge", "更新镜像", "升级 LoopForge", "重新部署", "装到新机器上", "检查是否正常", "跑一下 e2e". Also use it when the platform is unhealthy, when LOOP runs or conversations fail to start their sandbox, or when the starter LOOPs are missing, even if the user does not mention the scripts.
---

# Deploy LoopForge

The repository does the work in three scripts. `deploy.sh` deploys or updates
the installation, `smoke-test.sh` checks a running one, `e2e-test.sh` runs
upstream's API tests on a new, empty one. Your part is to run them in the
right place with the right options, and to turn what they print into the next
steps for the user. All three explain themselves with `--help`.

## 1. Work out where you are

The scripts drive Docker on the machine that hosts the installation, and the
platform starts its sandboxes on that same Docker.

- **On the Docker host** (no `/.dockerenv`): run them from the checkout.
- **Inside a LoopForge container** (`/usr/local/bin/loopforge-start` exists,
  which includes every LoopForge sandbox): the scripts refuse to run. Give
  the user the commands to run on the host.
- **Inside the T3 Code container** (`/usr/local/bin/t3-start` exists):
  `docker` there is the container's own nested daemon. A deployment works
  there, but it lives inside T3's container, and its port is not reachable
  from outside. For a real installation run the scripts on the host: on a
  Mac host with the bridge set up, `mac ./deploy.sh` from the checkout under
  `/root/git`; otherwise give the user the commands.
- **No checkout yet**: `git clone https://github.com/imlida/loopforge-docker.git ~/git/loopforge-docker`.

## 2. Deploy

```bash
./deploy.sh
```

It checks Docker, creates `.env` (this installation's secrets, the data
directory `~/loopforge-data`, the host's time zone; existing lines are never
changed), pulls the images, finds the Docker socket for the sandboxes, starts
MySQL and the platform, waits for the starter catalog, fetches the agent
browser image and prints the address. It is safe to repeat, and repeating it
is how you update. A failure ends with one line, `deploy: <reason>`, and a
non-zero exit status.

Options, and when each one is right:

- `--build` builds the checkout instead of pulling the platform image. Use it
  when the checkout differs from what is published (local edits, commits not
  on `main` yet) or when Docker Hub cannot be reached.
- `--no-pull` uses the images already on the machine, untouched.
- `--no-browser` skips the 450 MB browser image from ghcr.io; the first LOOP
  run that uses the browser fetches it instead. Use it when ghcr.io is slow or
  unreachable (then also say so to the user).

Before you update an installation that is in use: a new image recreates the
platform container, which gives running agent turns up to a minute and then
stops them. Say so, and ask when the user has work running.

## 3. Pass on the result

- **Address.** `http://localhost:8090` on the machine, and the LAN address
  `deploy.sh` prints. Plain HTTP; for anything beyond a trusted network the
  user needs a reverse proxy with HTTPS (then `AGENTFLOW_SECURE_COOKIES=true`
  and `AGENTFLOW_PUBLIC_URL` in `.env`).
- **First account.** When `deploy.sh` says no account exists yet, tell the
  user to create theirs now: the first account becomes the administrator,
  and anyone who can reach the address could take it. Once the team is in,
  suggest `AGENTFLOW_ALLOW_SIGNUP=false` in `.env` plus `./deploy.sh`.
- **Next steps** are in the platform: the home page guide adds a model key,
  connects a repository and picks a LOOP. Nothing to sign in on the command
  line.
- **`.env`.** It holds the database password and the keys that seal stored
  credentials. Tell the user to keep a copy with their backups.

## 4. Verify

```bash
./smoke-test.sh
```

It changes nothing and ends with `N passed, 0 failed, K skipped` when all is
well. A `skip` names a check that does not apply (no browser image yet, the
first health check still to come), so it is not a failure. Report failures
with the lines the script printed under them.

`--full` also kills the platform process, restarts the container and then
`SIGKILL`s it. That is for test instances and CI. On a live installation it
interrupts running work, so do not use it there unless the user asks for
exactly that.

`./e2e-test.sh` runs upstream's API tests (LOOP runs in Docker sandboxes,
about two minutes). It signs up the first account itself, so it only runs on
a new, empty installation and refuses otherwise. To run it for an
installation that is in use, start a test instance
([references/test-instance.md](references/test-instance.md)).

## What not to do

- `docker compose down -v`, or removing the `loopforge-mysql` /
  `loopforge-data` volumes. They hold the database and the sessions. Plain
  `docker compose down` keeps them and is fine.
- Deleting or regenerating `.env` for an existing installation. The database
  password and the credential keys in it cannot be recovered; `deploy.sh`
  refuses to make a new `.env` next to an existing database.
- Changing `LOOPFORGE_NAME` or `LOOPFORGE_DATA_DIR` on an existing
  installation: the platform starts from empty volumes or an empty data
  directory (move the data first if that is the goal).
- Giving the `mysql` service a `TZ`. The platform stores times as UTC and
  MySQL's clock has to agree.
- Editing `docker-compose.yml` for one machine's needs. Put those into
  `docker-compose.override.yml`, which Compose merges in and git ignores.

## When something fails

| What you see | Likely cause | What to do |
|---|---|---|
| `deploy: the Docker daemon does not answer` | OrbStack / Docker Desktop not running, or this user may not use Docker | Start it; on Linux `sudo systemctl start docker`, and check the `docker` group |
| `deploy: ... is not on this machine` after a failed pull | Docker Hub unreachable | `./deploy.sh --build` (MySQL still needs one pull, or a mirror in the Docker daemon config) |
| `deploy: the database volume ... exists, but .env has no LOOPFORGE_DB_PASSWORD` | `.env` was lost or the checkout is new | Restore the old `.env`. Only if the data may go: `docker volume rm` the two volumes the message names |
| `port is already allocated` | Something else listens on 8090 | `AGENTFLOW_HTTP_PORT=<port>` in `.env`, then `./deploy.sh` |
| `deploy: the platform was not ready` / `keeps exiting` | MySQL unreachable or the platform crashes | Read the log lines printed above it; `docker exec loopforge supervisorctl status`, `docker compose logs mysql` |
| deploy step 4: neither socket reaches the daemon; smoke test: "another Docker daemon" | Unusual Docker setup (remote daemon, custom socket) | `LOOPFORGE_DOCKER_SOCKET=<socket path as the daemon sees it>` in `.env`. A remote daemon is not supported: sandboxes need the same files |
| LOOP runs fail to start a sandbox; smoke test: data directory "not a bind mount of the same host path" | The data directory is mounted elsewhere, or on macOS lies outside the folders shared with Docker's VM | Keep `LOOPFORGE_DATA_DIR` under the home directory, same path on both sides (README, "Sandboxes") |
| `starter catalog: failed` | The seeding could not reach MySQL or a migration failed | `docker logs loopforge 2>&1 \| grep loopforge-seed`, fix, then `docker exec loopforge loopforge-seed --force` |
| Browser runs fail with a pull error | ghcr.io unreachable from the host | Retry later, or set `AGENTFLOW_BROWSER_IMAGE` in `.env` to a mirror of `ghcr.io/tencent/loopforge:browser-<version>` |

For anything else, `docker compose logs --tail 100 loopforge` is the place to
look, and the README explains why each part is built the way it is.
