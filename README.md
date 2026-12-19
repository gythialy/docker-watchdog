# docker-watchdog

A generic, least-privilege watchdog for Docker hosts: one container polls
per-target health checks through a filtered Docker socket proxy and pushes
heartbeats to [uptime-kuma](https://github.com/louislam/uptime-kuma).
Targets that need it can restart their container (`restart` mode); targets
that only need visibility stay in `observe` mode.

Motivating case: a container auto-updater entered a crash loop (illegal
instruction on a CPU without the required SIMD extensions) before writing
any log line, so the containers it maintained silently stopped updating.
`docker ps` still showed the updater as "Restarting", but nothing alerted
on it. This watchdog exists to make that class of failure loud.

## Architecture

```text
socket-access (internal network, single subnet)
  docker-socket-proxy    read-only socket mount, allowlist enforced
  docker-watchdog        poll loop, target fragments, kuma push

docker-watchdog ──GET /containers/<name>/json──▶ docker-socket-proxy ──▶ /var/run/docker.sock
                ──POST /containers/<allow>/restart─▶
                ──HTTP health checks + kuma push──▶ application network / kuma
```

| Component | Role |
| --- | --- |
| `docker-socket-proxy` ([wollomatic/socket-proxy](https://github.com/wollomatic/socket-proxy)) | Forwards only allowlisted API calls. Runs rootless (`65534` + docker group), socket mounted read-only, reachable only from the internal `socket-access` network and only from the allowed subnet |
| `docker-watchdog` | `alpine + curl + jq` shell daemon. Sources every `targets/*.sh` fragment, runs its `check`, tracks consecutive failures, applies a per-hour restart budget, pushes heartbeats |
| `targets/*.sh` | One file per supervised container. New target = new file + env vars, no core changes |
| uptime-kuma | Owns alerting. Each target has a `push` monitor; notification channels (Telegram etc.) live in kuma, not here |

Why a proxy instead of mounting the socket into the watchdog: the watchdog
only needs `inspect` for any container and `restart` for an explicit
allowlist. `create`, `exec`, `ps`, `version` and everything else stay
refused (403), so a compromised watchdog cannot create containers or run
commands in them.

## Repository layout

```text
.
├── watchdog.sh              core loop (see contract below)
├── Dockerfile               alpine:3.22 + curl + jq + tzdata (~15 MB)
├── targets/
│   ├── cloudflared.sh       restart-mode example: tunnel classification
│   ├── freshdock.sh         observe-mode example: container status only
│   └── example.sh.template  skeleton for new targets
├── docker-compose.example.yaml
├── .env.watchdog.example    copy to .env.watchdog (chmod 600)
└── LICENSE                  MIT
```

## Target contract

Each fragment is sourced by `watchdog.sh` and sets:

| Variable / function | Meaning |
| --- | --- |
| `TARGET_NAME` | Short id, also the state directory name (required) |
| `TARGET_CONTAINER` | Docker container name to inspect (required) |
| `TARGET_MODE` | `observe` (default) or `restart` |
| `TARGET_INTERVAL` | Seconds between checks for this target (default 60) |
| `KUMA_PUSH_URL` | Full push URL for this target (optional; kuma or Gatus external endpoint) |
| `PUSH_TOKEN` | Bearer token for Gatus push mode (target sets it from its env; optional) |
| `check STATE_DIR` | Prints `<up\|down\|pending> <msg>`; the `down`/`pending` distinction lets restart-mode targets separate "restartable" failures from "alert only" ones |
| `restart_container reason` | Performs the restart; required in restart mode. Must treat HTTP 204 as success (Docker restart returns 204) |
| `confirm_ok` | Optional; exit 0 when the target recovered after a restart |

Core behavior per cycle: inspect → `check` → classify → update consecutive
failure count → (restart mode only) restart when failures reach
`FAIL_THRESHOLD` (default 2) and the hourly budget
(`MAX_RESTARTS_PER_HOUR`, default 2) allows → push heartbeat with
URI-encoded `msg` (messages commonly contain spaces and `=`).

Helpers available to fragments: `fetch URL FILE` (prints HTTP status,
`000` on failure, with retries), `inspect_state CONTAINER` (prints
`<Status> <RestartCount> <ExitCode>`).

## Included targets

### `targets/cloudflared.sh` (restart mode)

Classifies tunnel health from four signals and only restarts when the
failure is attributable to the tunnel itself:

| Signal | Source |
| --- | --- |
| tunnel readiness | `CF_READY_URL` (cloudflared `/ready`) |
| origin health | `ORIGIN_URL` |
| public health / app | `PUBLIC_BASE_URL/healthz`, `PUBLIC_BASE_URL/app/` |

| Classification | Result | Restart? |
| --- | --- | --- |
| `/ready` not 200, or edge error 1033 in body | `down` (tunnel) | yes |
| public 404 while tunnel and origin healthy (ingress gap) | `down` (ingress) | yes |
| origin unhealthy | `pending` (origin) | no |
| other edge errors | `pending` (edge) | no |
| all 2xx/redirects | `up` | — |

After restart it polls `/ready` until `RESTART_WAIT` (default 90s).

### `targets/freshdock.sh` (observe mode)

Reads `State.Status` via the proxy: `running` → up, anything else → down.
`RestartCount` is included in the push message for traceability only — it
is cumulative for the container lifetime and never resets, so comparing it
against a threshold produces false downs on long-lived containers.

## Deployment

1. Create one `push` monitor per target in uptime-kuma (interval 300,
   bind your notification). Copy the push URLs into `.env.watchdog`:

   ```sh
   cp .env.watchdog.example .env.watchdog
   chmod 600 .env.watchdog
   ```

2. Adjust `RESTART_ALLOW` in `.env.watchdog` to the containers the
   watchdog may restart (comma-separated). This value is interpolated
   into the proxy allowlist at `docker compose` time.

3. Start (prebuilt image, no build on the host):

   ```sh
   cp docker-compose.example.yaml docker-compose.yaml
   docker compose up -d
   ```

   The watchdog image is published to GHCR as
   `ghcr.io/gythialy/docker-watchdog` (`latest` and `vX.Y.Z`). To build
   locally instead, replace `image:` with `build: .` in
   `docker-compose.yaml` and run `docker compose up -d --build`.

4. Verify:

   ```sh
   docker exec docker-watchdog /usr/local/bin/watchdog.sh --once cloudflared
   docker exec docker-watchdog /usr/local/bin/watchdog.sh --once freshdock
   curl -s http://docker-socket-proxy:2375/_ping   # from the watchdog netns
   ```

Adding a target: copy `targets/example.sh.template` to `targets/<name>.sh`,
add its push URL to `.env.watchdog`, rebuild and republish the image (see
Build), then `docker compose pull && docker compose up -d` on the host.
The proxy needs a restart only when a new container must become
restartable (`RESTART_ALLOW` change).

## Build and publish

Images are built in GitHub Actions (never on the monitored host) and pushed to GHCR. A local multi-arch build works the same way:

```sh
# multi-arch (amd64 + arm64), push latest and the git tag
docker buildx build --platform linux/amd64,linux/arm64 \
  -t ghcr.io/gythialy/docker-watchdog:latest \
  -t ghcr.io/gythialy/docker-watchdog:v1.0.0 \
  --push .
```

CI builds the image on every push to `main` and on `v*` tags
(`.github/workflows/docker-publish.yml`, multi-arch amd64+arm64, pushed
to GHCR with the workflow token). Manual builds from a workstation remain
supported with the command above. Pin a version tag in production
(`image: ...:v1.0.0`) rather than tracking `latest`, and bump it
deliberately after verifying `--once` output on a test host.

## Proxy allowlist

| Method | Allowed | Notes |
| --- | --- | --- |
| GET | `/_ping`, `/containers/<name>/json` | inspect any container |
| POST | `/containers/${RESTART_ALLOW}/restart` | only allowlisted containers |
| HEAD / others | — | refused |

Caller identity is enforced twice: the proxy only listens on the internal
`socket-access` network, and `-allowfrom` restricts the source subnet to
that network. `version`, `ps`, `create`, `exec` return 403.

## Configuration reference

All runtime configuration is environment variables (compose `env_file`
`.env.watchdog` for secrets, service `environment` for the rest):

| Variable | Used by | Default |
| --- | --- | --- |
| `DOCKER_HOST` | core | `tcp://docker-socket-proxy:2375` |
| `TICK_INTERVAL` | core loop tick, seconds | `30` |
| `HTTP_TIMEOUT` | `fetch` helper, seconds | `10` |
| `RESTART_ALLOW` | proxy allowlist interpolation (compose-time) | `cloudflared` |
| `*_KUMA_PUSH_URL` | per-target push URLs in `.env.watchdog` | — |
| `PUSH_FORMAT` | push wire format: `kuma` (default) or `gatus` | `kuma` |
| `*_PUSH_TOKEN` | per-target bearer tokens for `PUSH_FORMAT=gatus` | — |
| `FAIL_THRESHOLD` | restart-mode targets: consecutive downs before restart | `2` |
| `MAX_RESTARTS_PER_HOUR` | restart-mode targets | `2` |
| `DRY_RUN=1` | cloudflared target: log restart intent, do not execute | off |
| `RESTART_WAIT` | cloudflared target: post-restart ready poll, seconds | `90` |

Per-target intervals (`TARGET_INTERVAL`) are declared inside each
fragment; the core tick only bounds how often intervals are re-evaluated.

## Debugging

```sh
docker exec docker-watchdog /usr/local/bin/watchdog.sh --once <target>
docker exec docker-watchdog /usr/local/bin/watchdog.sh --restart-only <target> manual-test
docker logs docker-watchdog          # state transitions, restart actions
docker logs docker-socket-proxy      # blocked requests are logged at WARN
```

Logs are one line per state change: `target=<name> state=<...>`,
`action=restart`, `action=restarted ready_after=<n>s`,
`action=suppressed reason=hourly_limit`.

Notes:

- Push `msg` is URI-encoded before sending; unencoded spaces/`=` in the
  message make curl fail with code 000 while everything else looks fine.
- HTTP checks use `--retry` because a container restart makes its health
  endpoint briefly unreachable; classification treats `000` as failure.
- `depends_on` only guarantees start order. First-cycle failures while
  the proxy boots self-heal on the next tick.

## License

MIT. See [LICENSE](LICENSE).
