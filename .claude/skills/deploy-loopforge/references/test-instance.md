# A test instance next to the live installation

Use this to try a changed Dockerfile or script, a new LoopForge version, or
`e2e-test.sh` on the real host while the live installation keeps running. The
two share nothing but the image cache.

Every name in `docker-compose.yml` (containers, volumes, network) follows
`LOOPFORGE_NAME`, and the image, port and data directory are settings too. So
a copy of the checkout with its own `.env` is a separate installation. A
second `docker compose up` in the live checkout would not be: it would
replace the live containers.

## 1. Copy the checkout

On the host:

```bash
mkdir -p ~/test/loopforge-try
git -C ~/git/loopforge-docker ls-files -co --exclude-standard -z \
  | (cd ~/git/loopforge-docker && xargs -0 tar cf -) | tar xf - -C ~/test/loopforge-try
cd ~/test/loopforge-try
```

The live `.env` is not copied (git ignores it).

## 2. Give the copy its own names

Write its `.env` before the first `deploy.sh`, which then adds the secrets:

```bash
cat > .env <<EOF
LOOPFORGE_NAME=loopforge-try
LOOPFORGE_IMAGE=loopforge:try
AGENTFLOW_HTTP_PORT=8091
LOOPFORGE_DATA_DIR=$HOME/loopforge-try-data
EOF
```

All four matter: `LOOPFORGE_NAME` for containers, volumes and network,
`LOOPFORGE_IMAGE` so that `--build` does not retag the live image (it is also
the sandbox image), the port, and the data directory. Check before starting
anything; no `loopforge` / `loopforge-mysql` / `loopforge-data` may be left:

```bash
LOOPFORGE_DB_PASSWORD=x LOOPFORGE_DB_ROOT_PASSWORD=x AGENTFLOW_SESSION_SECRET=x \
  docker compose config | grep -E 'container_name|image:|published|    name:'
```

## 3. Deploy, test, remove

```bash
./deploy.sh --build --no-browser   # builds the copy as loopforge:try
./smoke-test.sh --full             # the disruptive checks are fine here
./e2e-test.sh                      # signs up its own administrator: fine here
docker compose down -v             # in the COPY only: removes the test volumes
docker image rm loopforge:try
rm -rf ~/loopforge-try-data        # root-owned files on Linux: sudo
cd .. && rm -rf loopforge-try
```

`down -v` is right here because the volumes are the test's own. Read the
directory you are in, and `docker compose config | grep '    name:'`, before
you run it. If sandboxes of the test instance are still attached to its
network, `down` reports that it cannot remove the network; `docker ps -a
--filter network=loopforge-try` lists them.
