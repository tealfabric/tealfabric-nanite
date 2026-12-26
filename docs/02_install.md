# Install

Preferred host: **Alpine Linux**, as a virtual machine or as a dedicated appliance disk. Both shapes need outbound TCP 443 to Tealfabric and a writable state directory. Neither needs an inbound port from the internet.

Default platform URL host is `tealfabric.io`:

```text
wss://tealfabric.io/api/v1/nanites/session
```

Replace that host only when Tealfabric (or your operator) gives you a different hostname.

## Recommended host resources

Size a dedicated Alpine VM or appliance for Nanite alone. The process holds one control session and forwards one HTTP call at a time; it does not need a large host.

| Resource | Recommended | Minimum | Notes |
|----------|-------------|---------|-------|
| **vCPU** | 1 | 1 | A second vCPU is optional headroom for OS and container runtime; Nanite itself is not CPU-bound. |
| **RAM** | 2 GiB | 1 GiB | Path A needs headroom for a one-shot `podman load` of the image archive. **1 GiB** can work for Path B (OpenRC, no container runtime) on a quiet host. |
| **Disk** | 8 GiB | 4 GiB | Attach a real virtual disk and install Alpine in **sys** mode onto it. Covers Alpine, Podman image layers, `apk` upgrades, and logs. Do **not** run Nanite from a live ISO / diskless ramdisk — `/tmp` and `/var` would be tmpfs and `podman load` will fail with no space left. |

Network: outbound TCP 443 to Tealfabric; LAN reachability to the private HTTP endpoint. No inbound ports for the Nanite.

## Before you start

1. In the Tealfabric console, create the Nanite.
2. Copy the install snippet when it appears. For Path A it is the enrollment token plus the CDN `curl … | sh -` line below.
3. The enrollment token is shown once and expires after 15 minutes. Tealfabric stores only a hash of that token. Paste it into the host within that window.

Prerequisites on the host:

- Alpine installed to a persistent disk in **sys** mode (see Path A step 1). Not diskless / live-ISO-only.
- Reach the private HTTP endpoint the Nanite will call.
- Outbound TCP 443 to the platform host (default `tealfabric.io`).
- Disk for the state directory (default `/var/lib/tealfabric-nanite`), mode `0700`.
- Root (or equivalent) for package install and service start.

Local health binds `127.0.0.1` only. No inbound firewall opening is required for the Nanite itself.

## Choose an install shape

| Shape | Use when |
|-------|----------|
| **Alpine VM + container (`install.sh`)** | Fastest path. A normal Alpine VM (or any Alpine guest) runs Podman/Docker and the published image, with `chrony` enabled for NTP. |
| **Alpine appliance (OpenRC package)** | A dedicated Alpine disk that runs Nanite under OpenRC and self-upgrades with weekly `apk`. |

Both keep identity in `/var/lib/tealfabric-nanite`. Day-2 appliance behavior is in [Alpine appliance](08_alpine-appliance.md).

---

## Path A — Alpine VM with `install.sh` (recommended)

The installer is published at:

```text
https://cdn.tealfabric.io/nanite/install.sh
```

Run it on the Nanite VM with `curl … | sh -`. No repository checkout is required. On Alpine, `install.sh` installs Podman with `apk` when neither Docker nor Podman is present.

### 1. Install Alpine to disk (`setup-alpine`, **sys** mode)

Give the VM a virtual disk of at least **8 GiB** (see resources above). Boot the Alpine ISO, log in as root, and run the installer:

```sh
setup-alpine
```

Work through keyboard, hostname, interfaces, DNS, timezone, proxy, apk mirrors, SSH, and NTP as usual. At **Disk & Install**:

1. Choose the VM disk (for example `sda` or `vda`). Do **not** accept `none`.
2. Choose mode **`sys`** (traditional hard-disk install). That overwrites the chosen disk.

When `setup-alpine` finishes, reboot and boot from the **disk** (remove or uncheck the ISO in the hypervisor). Log in as root on the installed system.

Confirm root is on the disk, not tmpfs:

```sh
findmnt /
df -h /
# Expect a block device (e.g. /dev/vda3), not tmpfs, for /
```

If you already completed networking on a live ISO and only need to install to disk:

```sh
lsblk
setup-disk -m sys /dev/vda   # use the unused disk from lsblk
reboot
```

**Diskless** (`disk=none`) or staying on the live ISO leaves `/` in RAM. Podman then fills `/var/tmp` on tmpfs and fails with `no space left on device` while loading the Nanite image. **data** mode (RAM OS + disk `/var`) can work but is not the documented path; use **sys**.

### 2. Bring networking and base tools online (on the sys install)

After reboot from disk, ensure networking is up (often already configured by `setup-alpine`):

```sh
rc-service networking start
rc-update add networking boot
```

Point apk at **online** `main` and `community` for your Alpine version. After a CD/ISO-only session, apk may still list `/media/cdrom/apks`; on a finished **sys** install you normally want network mirrors. Podman is in **community**, not **main**.

```sh
ver=$(cut -d. -f1,2 /etc/alpine-release)
cat >/etc/apk/repositories <<EOF
https://dl-cdn.alpinelinux.org/alpine/v${ver}/main
https://dl-cdn.alpinelinux.org/alpine/v${ver}/community
EOF
apk update
apk add curl ca-certificates
```

Confirm the host can reach the CDN and Tealfabric:

```sh
curl -fsSI https://cdn.tealfabric.io/nanite/install.sh >/dev/null && echo ok
```

If you skip the repository rewrite, `install.sh` still enables matching online `main` + `community` before `apk add podman`.

### 3. Install and enroll (one shot)

Paste the enrollment token from the Tealfabric console (valid for 15 minutes). Prefer the full console snippet: it sets `NANITE_IMAGE_REF` (and usually `TF_NANITE_PLATFORM_URL`) for you. Platform URL otherwise defaults to `wss://tealfabric.io/api/v1/nanites/session`. With no image override, the script reads `https://cdn.tealfabric.io/nanite/latest/release.json` and downloads that release's archive for this architecture (`amd64` or `arm64`).

```sh
# Minimal (uses CDN latest semver when NANITE_IMAGE_REF is unset)
export TF_NANITE_ENROLLMENT_TOKEN='paste-once'
curl -fsSL https://cdn.tealfabric.io/nanite/install.sh | sh -
```

```sh
# Console snippet shape (recommended)
export TF_NANITE_PLATFORM_URL='wss://tealfabric.io/api/v1/nanites/session'
export TF_NANITE_ENROLLMENT_TOKEN='paste-once'
export NANITE_IMAGE_REF='registry.example/tealfabric-nanite:0.1.0'   # from Tealfabric
curl -fsSL https://cdn.tealfabric.io/nanite/install.sh | sh -
```

(`bash -` works the same if bash is installed; Alpine ships `sh`.)

What the script does, in order:

1. Selects Podman or Docker, or on Alpine enables online **main** + **community**, installs Podman with `apk`, and starts `cgroups`. Run as root so Podman is rootful; Alpine’s rootless `subuid`/`subgid` warning then does not apply.
2. Resolves the image, in order: `--image`, `TF_NANITE_IMAGE`, `NANITE_IMAGE_REF`, else `TF_NANITE_CHANNEL` / `--channel`, else `latest/release.json` → that release's archive for this arch.
3. For an `https://` image URL: downloads the `.tar.gz` archive, verifies `SHA256SUMS` when present, gunzips it, reads `image_tag` from sibling `release.json`, and `podman`/`docker load`s the image. For a non-URL reference: `pull`.
4. Creates `/var/lib/tealfabric-nanite` mode `0700`.
5. Starts the container with `--restart=always`, mounts the state directory, and passes the platform URL and enrollment token for the first run.
6. Enables boot start. Podman does not start containers on reboot: the script installs an OpenRC service (or a systemd unit) named after the container and adds it to the default runlevel. Docker keeps `--restart=always` and the script enables the Docker daemon so that policy runs after reboot.
7. Installs and enables `chrony` (with `chronyd` on default) before the container starts. The `chrony` configuration keeps this host’s existing server lines but pins `cdn.tealfabric.io` with `iburst`; `install.sh` also runs `chronyc makestep` to step the clock so enrollment is not rejected with `clock_skew`.
8. Waits for `nanite_id` in the state directory and prints it.

After enrollment, the bearer secret is on disk. The enrollment token is not required again. The boot service starts the container after a host reboot. `--restart=always` restarts the process if it exits while the host is up. NTP runs independently of Nanite, so time correction continues even after the enrollment token’s 15-minute window has expired.

The CDN must serve this repository's `install.sh` at `https://cdn.tealfabric.io/nanite/install.sh` (published by `tealfabric-nanite-ci` / `deploy-nanite.yml`). An older CDN copy that only accepts `--image` prints `NANITE_IMAGE_REF is unset` and ignores the env var — republish after merging, or pipe a local checkout: `sh ./install.sh`.

### Optional overrides

Set these before the `curl | sh -` line when needed:

```sh
export TF_NANITE_PLATFORM_URL='wss://tealfabric.io/api/v1/nanites/session'   # default already
export NANITE_IMAGE_REF='https://cdn.tealfabric.io/nanite/0.1.0/tealfabric-nanite-linux-amd64.tar.gz'
export TF_NANITE_CHANNEL=0.1.0
export TF_NANITE_STATE_DIR=/var/lib/tealfabric-nanite
export TF_NANITE_CONTAINER_NAME=tealfabric-nanite
export TF_NANITE_RUNTIME=docker   # podman | docker; default is podman when both are installed
```

Or pass flags after `sh -s --`:

```sh
export TF_NANITE_ENROLLMENT_TOKEN='paste-once'
curl -fsSL https://cdn.tealfabric.io/nanite/install.sh | sh -s -- \
  --image https://cdn.tealfabric.io/nanite/0.1.0/tealfabric-nanite-linux-amd64.tar.gz
```

| Flag / env | Purpose |
|------------|---------|
| `--image` / `TF_NANITE_IMAGE` / `NANITE_IMAGE_REF` | CDN archive URL or OCI pull reference. Default: latest semver from CDN `latest/`. |
| `--channel` / `TF_NANITE_CHANNEL` | Pin a CDN folder (`0.1.0`, `nightly-build`, …) when no image is set. |
| `--ca-file` | Corporate PEM mounted read-only as `TF_NANITE_CA_BUNDLE`. |
| `--state-dir` / `TF_NANITE_STATE_DIR` | Host path for identity and bearer (default `/var/lib/tealfabric-nanite`). |
| `--name` / `TF_NANITE_CONTAINER_NAME` | Container name (default `tealfabric-nanite`). |
| `TF_NANITE_PLATFORM_URL` | Control-channel URL (default `wss://tealfabric.io/api/v1/nanites/session`). |
| `TF_NANITE_NTP_SERVER` | NTP server configured for `chrony` on Alpine hosts (default `cdn.tealfabric.io`). |
| `TF_NANITE_CDN_BASE` | CDN prefix (default `https://cdn.tealfabric.io/nanite`). |

### 4. Confirm (Path A)

```sh
wget -qO- http://127.0.0.1:8787/health
cat /var/lib/tealfabric-nanite/nanite_id
```

In Tealfabric, open **Nanites**. The record should show **Connected**. `enrolled` and `connected` should be `true`, and `nanite_id` should match the console.

### Corporate TLS inspection (optional)

```sh
export TF_NANITE_ENROLLMENT_TOKEN='paste-once'
curl -fsSL https://cdn.tealfabric.io/nanite/install.sh | sh -s -- --ca-file /path/to/corp.pem
```

The entrypoint appends that PEM to the public roots and sets `NODE_EXTRA_CA_CERTS`. The Nanite still checks the Tealfabric hostname. A release that ships an SPKI pin refuses to start when `TF_NANITE_CA_BUNDLE` is also set. See [Security](05_security.md).

### Dry run (optional)

```sh
TF_NANITE_INSTALL_DRY_RUN=1 curl -fsSL https://cdn.tealfabric.io/nanite/install.sh | sh -
```

Prints the planned `pull`/`load` and `run` lines without calling the container runtime. From a local checkout: `TF_NANITE_INSTALL_DRY_RUN=1 ./install.sh`.

### Update a container install

Re-run the same `curl | sh -` flow (or pin `TF_NANITE_IMAGE` to a newer archive) and recreate the container with the **same** state directory. That host does not run `apk upgrade` for Nanite updates and does not reboot for Nanite updates.

---

## Path B — Alpine appliance (OpenRC package)

Use this when the disk should do little else and should self-upgrade with weekly `apk`. Layout and upgrade behavior: [Alpine appliance](08_alpine-appliance.md).

### 1. Install Alpine on the appliance disk

Same as Path A step 1: run `setup-alpine`, select the appliance disk, choose **`sys`**, reboot from that disk (not the ISO). Do not use diskless / live-ISO-only. Then configure networking and apk mirrors the same way as Path A step 2.

### 2. Add the Tealfabric Nanite apk repository

List Alpine mirrors and the signed repository that publishes `tealfabric-nanite` in `/etc/apk/repositories`. Exact lines are site-specific; use the repository URL and signing key from your Tealfabric operator or release notes.

```sh
# Example shape — replace with the published repo URL and key from your release notes
# echo 'https://cdn.tealfabric.io/apk/v3.22/main' >> /etc/apk/repositories
# wget -O /etc/apk/keys/tealfabric@….rsa.pub 'https://cdn.tealfabric.io/apk/…'
apk update
```

### 3. Install the package

```sh
apk add tealfabric-nanite
```

The package installs the app under `/usr/lib/tealfabric-nanite`, the official Node.js 26 musl build under `/usr/local` (it does **not** depend on Alpine's `nodejs` package), OpenRC unit `/etc/init.d/tealfabric-nanite`, and example config under `/etc/tealfabric-nanite`.

### 4. Configure platform URL

```sh
cp /etc/tealfabric-nanite/config.env.example /etc/tealfabric-nanite/config.env
```

Edit `/etc/tealfabric-nanite/config.env` so at least the platform URL is set (default host `tealfabric.io`):

```sh
TF_NANITE_PLATFORM_URL=wss://tealfabric.io/api/v1/nanites/session
TF_NANITE_STATE_DIR=/var/lib/tealfabric-nanite
TF_NANITE_LOCAL_HEALTH_PORT=8787
```

For a corporate intercepting CA, place the PEM at `/etc/tealfabric-nanite/extra-ca.pem` and set `TF_NANITE_CA_BUNDLE` in that file.

### 5. Enroll on first start

Export the one-time token for the first start only (OpenRC inherits the environment for that invocation, or set it in a one-shot wrapper your site uses). Then enable and start the service:

```sh
export TF_NANITE_ENROLLMENT_TOKEN='paste-once'
rc-update add tealfabric-nanite default
rc-service tealfabric-nanite start
rc-service tealfabric-nanite status
```

After a successful enroll, the bearer secret lives under `/var/lib/tealfabric-nanite`. Do not leave the enrollment token in `config.env`.

### 6. Confirm (Path B)

```sh
wget -qO- http://127.0.0.1:8787/health
cat /var/lib/tealfabric-nanite/nanite_id
rc-service tealfabric-nanite status
```

In Tealfabric, open **Nanites** and confirm **Connected**.

Weekly idle-gated `apk upgrade` (and optional reboot after a kernel update) is described in [Alpine appliance](08_alpine-appliance.md).

---

## Build the image yourself

```sh
docker build -t tealfabric-nanite:0.1.0 .
# Optional pin supplied at build. Do not commit the pin value.
docker build --build-arg NANITE_SPKI_SHA256="$NANITE_SPKI_SHA256" -t tealfabric-nanite:0.1.0 .
```

The image is based on `node:26-alpine`. It includes this app, the entrypoint, `wget`, and Alpine `ca-certificates`. Leave `NANITE_SPKI_SHA256` empty when the release has no pin.

Then point `install.sh` at your local tag:

```sh
export TF_NANITE_PLATFORM_URL='wss://tealfabric.io/api/v1/nanites/session'
export TF_NANITE_ENROLLMENT_TOKEN='paste-once'
./install.sh --image tealfabric-nanite:0.1.0
```

## Run without a container

Node.js 26 is required (see `.nvmrc`). Prefer Path A or B on Alpine for production.

```sh
npm ci
npm run build
export TF_NANITE_PLATFORM_URL='wss://tealfabric.io/api/v1/nanites/session'
export TF_NANITE_STATE_DIR=/var/lib/tealfabric-nanite
export TF_NANITE_ENROLLMENT_TOKEN='paste-once'
mkdir -p "$TF_NANITE_STATE_DIR"
chmod 700 "$TF_NANITE_STATE_DIR"
node dist/main.js
```

For development without a build step:

```sh
node --import tsx src/main.ts
```

CDN publishes are built by the GitLab project `tealfabric-nanite-ci` and published with `tealfabric-infra` `deploy-nanite.yml`.
