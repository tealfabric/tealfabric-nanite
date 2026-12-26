# Tealfabric Nanite v0.2.0

**Installer and Alpine operations release** — 26 December 2026

Tealfabric Nanite is a tenant-installed Node.js 26 process that opens an **outbound-only** WebSocket to Tealfabric and forwards prepared HTTP calls to private endpoints on the tenant network. This release focuses on more reliable host setup and day-2 operations on Alpine Linux. The forwarding behavior, session contract, security model, and install shapes are unchanged.

## Highlights

- **Starts after a host reboot** — the installer enables a container boot service instead of relying on `--restart=always` alone. On OpenRC it installs `/etc/init.d/<container>` and adds it to the default runlevel. Podman now starts the Nanite container after reboot, and a clean shutdown uses `SIGTERM` so the process can finish in-flight calls and send `goodbye`. On systemd it installs and enables the equivalent unit.
- **Docker is enabled for boot start** — on OpenRC hosts using Docker, the installer enables the Docker daemon so `--restart=always` takes effect after reboot. On systemd it enables `docker.service`.
- **NTP on Alpine hosts** — `install.sh` installs and enables `chrony` before starting the Nanite, configures `cdn.tealfabric.io` as the NTP server (`TF_NANITE_NTP_SERVER` overrides it), and runs `chronyc makestep`. Fresh Alpine VMs no longer fail enrollment with `clock_skew` because their clock starts behind.
- **CDN install command in the README** — the pre-built image install flow is now the first thing operators see.

## Install from the CDN

```sh
export TF_NANITE_ENROLLMENT_TOKEN='paste-once'
curl -fsSL https://cdn.tealfabric.io/nanite/install.sh | sh -
```

The installer reads `latest/release.json`, downloads the `tealfabric-nanite-linux-<arch>.tar.gz` archive for `amd64` or `arm64`, verifies `SHA256SUMS`, loads the image, starts the container, and enables boot start. Pin a release with `TF_NANITE_CHANNEL=0.2.0`.

## Upgrade

- **Existing container installs** — re-run `install.sh` on the host. The state directory `/var/lib/tealfabric-nanite` is preserved. The new boot service and NTP setup are applied during the re-run.
- **Existing Alpine appliance installs** — update with `apk upgrade` as usual. The weekly idle-gated upgrade job continues to defer while a call is in flight and restarts Nanite when `tealfabric-nanite` or Node changed.

## Security and compatibility

The outbound-only control path, allowlist enforcement, state-directory permissions, TLS trust options, and session contract from v0.1.0 remain unchanged.

## Requirements

- Node.js **≥ 26** (image and appliance packages include the runtime)
- Outbound TCP **443** to Tealfabric
- LAN reachability to allowlisted private HTTP endpoints
- NTP access for hosts that need clock correction (Alpine installer configures `chronyd`)

## Documentation

Updated [Install](02_install.md) and [Troubleshooting](10_troubleshooting.md) guides describe boot start, NTP setup, and `clock_skew` recovery. All operator and security guides live under [`docs/`](README.md).
