#!/bin/sh
# Install Tealfabric Nanite from a CDN gzip image archive (.tar.gz) or an OCI pull ref.
#
# On a Nanite VM (no local checkout required):
#   export TF_NANITE_ENROLLMENT_TOKEN='paste-once'
#   curl -fsSL https://cdn.tealfabric.io/nanite/install.sh | sh -
#
# CDN archives are gzip-compressed docker/podman save streams:
#   https://cdn.tealfabric.io/nanite/<channel>/tealfabric-nanite-linux-<arch>.tar.gz
# install.sh downloads, verifies SHA256SUMS, gunzips, then podman/docker load.
#
# Optional overrides:
#   TF_NANITE_PLATFORM_URL  (default wss://tealfabric.io/api/v1/nanites/session)
#   NANITE_IMAGE_REF / TF_NANITE_IMAGE / --image
#     (default: latest semver from CDN latest/release.json)
#   TF_NANITE_CHANNEL / --channel  (optional pin: 0.1.0 | nightly-build | …)
#   TF_NANITE_RUNTIME       podman | docker (default: podman if on PATH, else docker)
#   TF_NANITE_NTP_SERVER    NTP server for Alpine hosts (default: cdn.tealfabric.io)
#   curl … | sh -s -- --image REGISTRY/tealfabric-nanite:TAG
#   [--ca-file PEM] [--state-dir DIR] [--name NAME]
#
# --restart=always only applies while the engine is already running. Podman does
# not start containers on boot. After the container is created, this script enables
# a boot service: OpenRC or systemd for Podman, or the Docker daemon so its
# restart policy runs after reboot.
set -eu

CDN_BASE=${TF_NANITE_CDN_BASE:-https://cdn.tealfabric.io/nanite}
# Prefer --image; else TF_NANITE_IMAGE; else platform snippet NANITE_IMAGE_REF.
IMAGE=${TF_NANITE_IMAGE:-${NANITE_IMAGE_REF:-}}
CA_FILE=""
STATE_DIR=${TF_NANITE_STATE_DIR:-/var/lib/tealfabric-nanite}
CONTAINER_NAME=${TF_NANITE_CONTAINER_NAME:-tealfabric-nanite}
RUN_TAG=${TF_NANITE_IMAGE_TAG:-}
# Empty channel → resolve the latest published release (CDN nanite/latest/).
CHANNEL=${TF_NANITE_CHANNEL:-}
TF_NANITE_PLATFORM_URL=${TF_NANITE_PLATFORM_URL:-wss://tealfabric.io/api/v1/nanites/session}
TF_NANITE_NTP_SERVER=${TF_NANITE_NTP_SERVER:-cdn.tealfabric.io}
export TF_NANITE_PLATFORM_URL

while [ $# -gt 0 ]; do
  case "$1" in
    --image)
      IMAGE=${2:-}
      shift 2
      ;;
    --ca-file)
      CA_FILE=${2:-}
      shift 2
      ;;
    --state-dir)
      STATE_DIR=${2:-}
      shift 2
      ;;
    --name)
      CONTAINER_NAME=${2:-}
      shift 2
      ;;
    --channel)
      CHANNEL=${2:-}
      shift 2
      ;;
    *)
      echo "unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

default_archive_arch() {
  case "$(uname -m)" in
    x86_64|amd64) printf '%s\n' amd64 ;;
    aarch64|arm64) printf '%s\n' arm64 ;;
    *)
      echo "unsupported architecture: $(uname -m); pass --image or set NANITE_IMAGE_REF" >&2
      exit 1
      ;;
  esac
}

download() {
  url=$1
  dest=$2
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "$url" -o "$dest"
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "$dest" "$url"
  else
    echo "curl or wget is required to download ${url}" >&2
    exit 1
  fi
}

# Resolve default image: pinned channel, else latest/release.json → release_key,
# else fall back to nightly-build (common before the first semver / latest pointer).
resolve_default_image() {
  arch=$(default_archive_arch)
  if [ -n "$CHANNEL" ]; then
    IMAGE="${CDN_BASE}/${CHANNEL}/tealfabric-nanite-linux-${arch}.tar.gz"
    return
  fi

  latest_meta="${CDN_BASE}/latest/release.json"
  latest_archive="${CDN_BASE}/latest/tealfabric-nanite-linux-${arch}.tar.gz"
  nightly_archive="${CDN_BASE}/nightly-build/tealfabric-nanite-linux-${arch}.tar.gz"

  if [ "${TF_NANITE_INSTALL_DRY_RUN:-}" = "1" ]; then
    IMAGE=$latest_archive
    return
  fi

  meta_tmp=$(mktemp)
  if download "$latest_meta" "$meta_tmp" 2>/dev/null; then
    release_key=$(sed -n 's/.*"release_key"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$meta_tmp" | head -n 1)
    archive_url=$(sed -n 's/.*"archive_url"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$meta_tmp" | head -n 1)
    rm -f "$meta_tmp"
    if [ -n "$release_key" ]; then
      IMAGE="${CDN_BASE}/${release_key}/tealfabric-nanite-linux-${arch}.tar.gz"
      echo "Using latest release ${release_key}"
      return
    fi
    if [ -n "$archive_url" ]; then
      IMAGE=$(printf '%s\n' "$archive_url" | sed "s|tealfabric-nanite-linux-[A-Za-z0-9_]*\.tar\(\.gz\)\{0,1\}|tealfabric-nanite-linux-${arch}.tar.gz|")
      echo "Using latest archive ${IMAGE}"
      return
    fi
  else
    rm -f "$meta_tmp"
  fi

  # HEAD-check latest archive; if missing, use nightly-build.
  if command -v curl >/dev/null 2>&1 && curl -fsSI "$latest_archive" >/dev/null 2>&1; then
    IMAGE=$latest_archive
    return
  fi
  if command -v wget >/dev/null 2>&1 && wget -q --spider "$latest_archive" 2>/dev/null; then
    IMAGE=$latest_archive
    return
  fi

  echo "CDN latest/ not published yet; falling back to nightly-build" >&2
  IMAGE=$nightly_archive
}

if [ -z "$IMAGE" ]; then
  resolve_default_image
fi

if [ -z "${TF_NANITE_PLATFORM_URL:-}" ]; then
  echo "TF_NANITE_PLATFORM_URL is required" >&2
  exit 1
fi

# Podman (and Docker) live in Alpine *community*, not main.
# Fresh ISO installs often keep only /media/cdrom/apks for main. Adding community
# alone then fails with missing so:libglib… because deps must come from matching
# online *main* + *community* for the same vX.Y.
ensure_alpine_apk_repos() {
  repos=${TF_NANITE_APK_REPOS:-/etc/apk/repositories}
  if [ ! -f "$repos" ]; then
    echo "Alpine apk repositories file missing: $repos" >&2
    exit 1
  fi
  if [ ! -f "${TF_NANITE_ALPINE_RELEASE:-/etc/alpine-release}" ]; then
    echo "Alpine release file missing: /etc/alpine-release" >&2
    exit 1
  fi

  version=$(cut -d. -f1,2 "${TF_NANITE_ALPINE_RELEASE:-/etc/alpine-release}")
  mirror_base=${TF_NANITE_ALPINE_MIRROR:-https://dl-cdn.alpinelinux.org/alpine}
  main_url="${mirror_base}/v${version}/main"
  community_url="${mirror_base}/v${version}/community"

  tmp=$(mktemp)
  has_net_main=0
  has_net_community=0

  # Rewrite repos: comment install media; uncomment network main/community lines.
  while IFS= read -r line || [ -n "$line" ]; do
    trimmed=$(printf '%s' "$line" | sed 's/^[[:space:]]*//')
    case "$trimmed" in
      \#*)
        rest=$(printf '%s' "$trimmed" | sed 's/^#[[:space:]]*//')
        case "$rest" in
          http://*/main|http://*/main/*|https://*/main|https://*/main/*|ftp://*/main|ftp://*/main/*)
            printf '%s\n' "$rest" >> "$tmp"
            has_net_main=1
            ;;
          http://*/community|http://*/community/*|https://*/community|https://*/community/*|ftp://*/community|ftp://*/community/*)
            printf '%s\n' "$rest" >> "$tmp"
            has_net_community=1
            ;;
          *)
            printf '%s\n' "$line" >> "$tmp"
            ;;
        esac
        ;;
      */media/*|*cdrom*)
        printf '%s\n' "#${trimmed}" >> "$tmp"
        ;;
      http://*/main|http://*/main/*|https://*/main|https://*/main/*|ftp://*/main|ftp://*/main/*)
        printf '%s\n' "$trimmed" >> "$tmp"
        has_net_main=1
        ;;
      http://*/community|http://*/community/*|https://*/community|https://*/community/*|ftp://*/community|ftp://*/community/*)
        printf '%s\n' "$trimmed" >> "$tmp"
        has_net_community=1
        ;;
      *)
        printf '%s\n' "$line" >> "$tmp"
        ;;
    esac
  done < "$repos"

  if [ "$has_net_main" -eq 0 ]; then
    printf '%s\n' "$main_url" >> "$tmp"
    echo "Enabled Alpine main repository: $main_url"
  fi
  if [ "$has_net_community" -eq 0 ]; then
    printf '%s\n' "$community_url" >> "$tmp"
    echo "Enabled Alpine community repository: $community_url"
  fi

  cat "$tmp" > "$repos"
  rm -f "$tmp"

  apk update
}

install_alpine_podman() {
  ensure_alpine_apk_repos
  # iptables: netavark needs the iptables binary for the default bridge network.
  # Nanite itself uses --network=host (below); still install iptables for tooling.
  apk add --no-cache podman iptables ip6tables
  # cgroups are required for both rootful and rootless on Alpine.
  if command -v rc-update >/dev/null 2>&1; then
    rc-update add cgroups default 2>/dev/null || rc-update add cgroups boot 2>/dev/null || true
    rc-service cgroups start 2>/dev/null || true
  fi
  # apk's post-install warns about rootless (subuid/subgid). This installer runs
  # rootful Podman when uid 0; ignore that warning. Non-root needs subordinate ids.
  if [ "$(id -u)" -ne 0 ]; then
    user=$(id -un)
    if ! grep -q "^${user}:" /etc/subuid 2>/dev/null \
      || ! grep -q "^${user}:" /etc/subgid 2>/dev/null; then
      cat >&2 <<EOF
Podman was installed, but this process is not root and ${user} has no
/etc/subuid + /etc/subgid ranges (needed for rootless Podman).
Re-run as root (recommended), or configure subordinate ids then re-run:
  echo '${user}:100000:65536' >> /etc/subuid
  echo '${user}:100000:65536' >> /etc/subgid
EOF
      exit 1
    fi
  fi
}

runtime=""
case "${TF_NANITE_RUNTIME:-}" in
  podman|docker)
    if ! command -v "$TF_NANITE_RUNTIME" >/dev/null 2>&1; then
      echo "TF_NANITE_RUNTIME=${TF_NANITE_RUNTIME} is not on PATH" >&2
      exit 1
    fi
    runtime=$TF_NANITE_RUNTIME
    ;;
  "")
    if command -v podman >/dev/null 2>&1; then
      runtime=podman
    elif command -v docker >/dev/null 2>&1; then
      runtime=docker
    elif [ -f /etc/alpine-release ]; then
      install_alpine_podman
      runtime=podman
    else
      cat >&2 <<'EOF'
Docker or Podman is required.
Debian or Ubuntu: sudo apt-get update && sudo apt-get install -y docker.io
Fedora: sudo dnf install -y podman
macOS: brew install --cask docker
EOF
      exit 1
    fi
    ;;
  *)
    echo "unknown TF_NANITE_RUNTIME: ${TF_NANITE_RUNTIME} (expected podman or docker)" >&2
    exit 1
    ;;
esac

# Alpine may already have podman from a prior attempt without iptables.
if [ -f /etc/alpine-release ] && [ "$runtime" = podman ] && ! command -v iptables >/dev/null 2>&1; then
  ensure_alpine_apk_repos
  apk add --no-cache iptables ip6tables
fi

# Alpine images include no NTP client. Without one the clock starts behind and
# enrollment fails with clock_skew. Install chrony and start it before Nanite.
install_alpine_ntp() {
  [ -f "${TF_NANITE_ALPINE_RELEASE:-/etc/alpine-release}" ] || return 0
  if [ "${TF_NANITE_INSTALL_DRY_RUN:-}" = "1" ]; then
    printf '%s\n' "apk add chrony (NTP server: ${TF_NANITE_NTP_SERVER})"
    printf '%s\n' "rc-update add chronyd default"
    return 0
  fi
  ensure_alpine_apk_repos
  apk add --no-cache chrony
  chrony_conf=${TF_NANITE_CHRONY_CONF:-/etc/chrony/chrony.conf}
  if [ -f "$chrony_conf" ]; then
    if grep -qxF "server ${TF_NANITE_NTP_SERVER} iburst" "$chrony_conf"; then
      :
    elif grep -q '^server ' "$chrony_conf"; then
      awk -v srv="${TF_NANITE_NTP_SERVER} iburst" '
        !done && /^server / { print "server " srv; done = 1; next }
        { print }
      ' "$chrony_conf" > "$chrony_conf.tmp"
      mv "$chrony_conf.tmp" "$chrony_conf"
    else
      printf '%s\n' "server ${TF_NANITE_NTP_SERVER} iburst" >> "$chrony_conf"
    fi
  fi
  case "$(boot_manager || true)" in
    openrc)
      _rc_update=$(tool_path rc-update || true)
      _rc_service=$(tool_path rc-service || true)
      if [ -n "$_rc_update" ]; then
        "$_rc_update" add chronyd default
      fi
      if [ -n "$_rc_service" ]; then
        "$_rc_service" chronyd start 2>/dev/null || true
      fi
      ;;
    systemd)
      _systemctl=$(tool_path systemctl || true)
      if [ -n "$_systemctl" ]; then
        "$_systemctl" enable --now chronyd.service
      fi
      ;;
  esac
  if _chronyc=$(tool_path chronyc 2>/dev/null); then
    _attempt=0
    while [ "$_attempt" -lt 15 ]; do
      if "$_chronyc" makestep >/dev/null 2>&1; then
        break
      fi
      _attempt=$((_attempt + 1))
      sleep 1
    done
  fi
}

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"

is_http=0
case "$IMAGE" in
  http://*|https://*) is_http=1 ;;
esac

# Host network: Nanite only dials outbound (and binds health on 127.0.0.1). Avoids
# netavark bridge/NAT, which fails on Alpine when iptables is missing.
args="run -d --name $CONTAINER_NAME --restart=always --network=host"
args="$args -v $STATE_DIR:/var/lib/tealfabric-nanite"
# Host syslog socket so JSON events reach local syslog (TF_NANITE_LOG includes syslog).
if [ -e /dev/log ]; then
  args="$args -v /dev/log:/dev/log"
fi
args="$args -e TF_NANITE_PLATFORM_URL"
args="$args -e TF_NANITE_STATE_DIR=/var/lib/tealfabric-nanite"
if [ -n "${TF_NANITE_ENROLLMENT_TOKEN:-}" ]; then
  args="$args -e TF_NANITE_ENROLLMENT_TOKEN"
fi
if [ -n "${TF_NANITE_ENDPOINT_PROXY:-}" ]; then
  args="$args -e TF_NANITE_ENDPOINT_PROXY"
fi
if [ -n "${HTTPS_PROXY:-}" ]; then
  args="$args -e HTTPS_PROXY"
fi
if [ -n "${NO_PROXY:-}" ]; then
  args="$args -e NO_PROXY"
fi
if [ -n "$CA_FILE" ]; then
  args="$args -v $CA_FILE:/etc/tealfabric-nanite/extra-ca.pem:ro"
  args="$args -e TF_NANITE_CA_BUNDLE=/etc/tealfabric-nanite/extra-ca.pem"
fi

load_archive() {
  archive_url=$1
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT

  case "$archive_url" in
    *.tar.gz|*.tgz) archive_file="$tmp/nanite.tar.gz" ;;
    *.tar) archive_file="$tmp/nanite.tar" ;;
    *)
      echo "CDN image URL must end in .tar.gz (or legacy .tar): ${archive_url}" >&2
      exit 1
      ;;
  esac

  echo "Downloading ${archive_url}"
  download "$archive_url" "$archive_file"

  sums_url=$(printf '%s' "$archive_url" | sed 's|/[^/]*$|/SHA256SUMS|')
  if download "$sums_url" "$tmp/SHA256SUMS" 2>/dev/null; then
    # SHA256SUMS names the published archive; rename to match before checking.
    # Prefer .tar.gz; accept legacy plain .tar. Do not use a subshell for the rename.
    published=$(awk '/tealfabric-nanite-linux-.*\.tar\.gz/{print $2; exit}' "$tmp/SHA256SUMS")
    if [ -z "$published" ]; then
      published=$(awk '/tealfabric-nanite-linux-.*\.tar$/{print $2; exit}' "$tmp/SHA256SUMS")
    fi
    if [ -n "$published" ]; then
      mv "$archive_file" "$tmp/$published"
      archive_file="$tmp/$published"
      (cd "$tmp" && sha256sum -c SHA256SUMS)
    fi
  else
    echo "SHA256SUMS not found next to the archive; continuing without checksum verify" >&2
  fi

  if [ -z "$RUN_TAG" ]; then
    meta_url=$(printf '%s' "$archive_url" | sed 's|/[^/]*$|/release.json|')
    if download "$meta_url" "$tmp/release.json" 2>/dev/null; then
      RUN_TAG=$(sed -n 's/.*"image_tag"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$tmp/release.json" | head -n 1)
    fi
  fi
  if [ -z "$RUN_TAG" ]; then
    RUN_TAG=tealfabric-nanite:latest
  fi

  load_file=$archive_file
  case "$archive_file" in
    *.tar.gz|*.tgz)
      if ! command -v gzip >/dev/null 2>&1; then
        echo "gzip is required to decompress ${archive_file}" >&2
        exit 1
      fi
      load_file="$tmp/nanite.tar"
      echo "Decompressing gzip archive"
      gzip -dc "$archive_file" > "$load_file"
      ;;
  esac

  echo "Loading image archive into ${runtime}"
  "$runtime" load -i "$load_file"
  # Drop the download temp dir only after a successful load (EXIT trap would fire on
  # function return in ash and delete the archive mid-load if set earlier).
  trap - EXIT
  rm -rf "$tmp"
}

# Locate a tool even when root's PATH omits /sbin (curl | sh, su without -).
tool_path() {
  _tool=$1
  _found=$(command -v "$_tool" 2>/dev/null || true)
  if [ -n "$_found" ]; then
    printf '%s\n' "$_found"
    return 0
  fi
  for _dir in /sbin /usr/sbin /bin /usr/bin; do
    if [ -x "$_dir/$_tool" ]; then
      printf '%s\n' "$_dir/$_tool"
      return 0
    fi
  done
  return 1
}

# openrc, systemd, or empty. OpenRC wins when it is the running init; a rc-update
# or systemctl on PATH still counts so a minimal Alpine PATH is enough.
boot_manager() {
  case "${TF_NANITE_BOOT_MANAGER:-}" in
    openrc|systemd)
      printf '%s\n' "$TF_NANITE_BOOT_MANAGER"
      return 0
      ;;
    "") ;;
    *)
      echo "unknown TF_NANITE_BOOT_MANAGER: ${TF_NANITE_BOOT_MANAGER}" >&2
      exit 1
      ;;
  esac
  if [ -d /run/openrc ] || [ -x /sbin/openrc ] || [ -x /usr/sbin/openrc ]; then
    if tool_path rc-update >/dev/null 2>&1; then
      printf '%s\n' openrc
      return 0
    fi
  fi
  if [ -d /run/systemd/system ]; then
    if tool_path systemctl >/dev/null 2>&1; then
      printf '%s\n' systemd
      return 0
    fi
  fi
  if tool_path rc-update >/dev/null 2>&1; then
    printf '%s\n' openrc
    return 0
  fi
  if tool_path systemctl >/dev/null 2>&1; then
    printf '%s\n' systemd
    return 0
  fi
  return 1
}

require_service_name() {
  case "$CONTAINER_NAME" in
    ""|-*|*[!A-Za-z0-9_.-]*)
      echo "container name cannot be a boot service (use letters, digits, '.', '_', '-'): ${CONTAINER_NAME}" >&2
      exit 1
      ;;
  esac
}

enable_docker_openrc() {
  if [ "${TF_NANITE_INSTALL_DRY_RUN:-}" = "1" ]; then
    printf '%s\n' "rc-update add docker default"
    return 0
  fi
  _init_dir=${TF_NANITE_INIT_DIR:-/etc/init.d}
  if [ ! -x "${_init_dir}/docker" ] && [ ! -x /etc/init.d/docker ]; then
    echo "Docker has no OpenRC service at /etc/init.d/docker. Enable the Docker daemon at boot so --restart=always starts Nanite after reboot." >&2
    exit 1
  fi
  _rc_update=$(tool_path rc-update)
  "$_rc_update" add docker default
  echo "Enabled OpenRC service docker so Nanite starts on boot"
}

enable_container_openrc() {
  _init_dir=${TF_NANITE_INIT_DIR:-/etc/init.d}
  _init_file="${_init_dir}/${CONTAINER_NAME}"
  _runtime_bin=$(tool_path "$runtime")
  if [ "${TF_NANITE_INSTALL_DRY_RUN:-}" = "1" ]; then
    printf '%s\n' "install ${_init_file}"
    printf '%s\n' "rc-update add ${CONTAINER_NAME} default"
    printf '%s\n' "rc-service ${CONTAINER_NAME} start"
    return 0
  fi
  if [ -e "$_init_file" ] && ! grep -q 'tealfabric-nanite-install.sh' "$_init_file"; then
    echo "OpenRC service ${CONTAINER_NAME} already exists and was not created by install.sh; leaving it in place" >&2
    return 0
  fi
  mkdir -p "$_init_dir"
  # Alpine's /etc/init.d/podman starts the API and then filters restart-policy=always
  # AND unless-stopped, which matches no container. Start this container by name.
  cat > "$_init_file" <<EOF
#!/sbin/openrc-run
# tealfabric-nanite-install.sh — start the ${CONTAINER_NAME} container on boot.

name="\$RC_SVCNAME"
description="Tealfabric Nanite container"

depend() {
  need net
  after firewall
  use cgroups
}

start() {
  ebegin "Starting \$RC_SVCNAME"
  running=\$("${_runtime_bin}" inspect -f '{{.State.Running}}' '${CONTAINER_NAME}' 2>/dev/null || true)
  case "\$running" in
    true) eend 0 ;;
    *) "${_runtime_bin}" start '${CONTAINER_NAME}'; eend \$? ;;
  esac
}

stop() {
  ebegin "Stopping \$RC_SVCNAME"
  if ! "${_runtime_bin}" stop -t 20 '${CONTAINER_NAME}'; then
    running=\$("${_runtime_bin}" inspect -f '{{.State.Running}}' '${CONTAINER_NAME}' 2>/dev/null || true)
    if [ "\$running" = "true" ]; then
      eend 1
      return 1
    fi
  fi
  eend 0
}
EOF
  chmod 755 "$_init_file"
  _rc_update=$(tool_path rc-update)
  _rc_service=$(tool_path rc-service)
  if [ -x /etc/init.d/cgroups ]; then
    "$_rc_update" add cgroups default 2>/dev/null || "$_rc_update" add cgroups boot 2>/dev/null || true
  fi
  "$_rc_update" add "$CONTAINER_NAME" default
  # Container is already running from this install. Mark the service started so
  # shutdown stops it (SIGTERM, goodbye) and the next boot starts it.
  "$_rc_service" "$CONTAINER_NAME" start
  echo "Enabled OpenRC service ${CONTAINER_NAME} (starts on boot)"
}

enable_docker_systemd() {
  if [ "${TF_NANITE_INSTALL_DRY_RUN:-}" = "1" ]; then
    printf '%s\n' "systemctl enable docker.service"
    return 0
  fi
  _systemctl=$(tool_path systemctl)
  "$_systemctl" enable docker.service
  echo "Enabled systemd service docker so Nanite starts on boot"
}

enable_container_systemd() {
  _unit_dir=${TF_NANITE_SYSTEMD_DIR:-/etc/systemd/system}
  _unit_file="${_unit_dir}/${CONTAINER_NAME}.service"
  _runtime_bin=$(tool_path "$runtime")
  if [ "${TF_NANITE_INSTALL_DRY_RUN:-}" = "1" ]; then
    printf '%s\n' "install ${_unit_file}"
    printf '%s\n' "systemctl enable --now ${CONTAINER_NAME}.service"
    return 0
  fi
  if [ -e "$_unit_file" ] && ! grep -q 'tealfabric-nanite-install.sh' "$_unit_file"; then
    echo "systemd unit ${CONTAINER_NAME}.service already exists and was not created by install.sh; leaving it in place" >&2
    return 0
  fi
  mkdir -p "$_unit_dir"
  cat > "$_unit_file" <<EOF
# tealfabric-nanite-install.sh — start the ${CONTAINER_NAME} container on boot.
[Unit]
Description=Tealfabric Nanite
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=180
TimeoutStopSec=40
ExecStart=/bin/sh -c 'running=\$(${_runtime_bin} inspect -f "{{.State.Running}}" ${CONTAINER_NAME} 2>/dev/null || true); [ "\$running" = true ] || ${_runtime_bin} start ${CONTAINER_NAME}'
ExecStop=/bin/sh -c '${_runtime_bin} stop -t 20 ${CONTAINER_NAME}; running=\$(${_runtime_bin} inspect -f "{{.State.Running}}" ${CONTAINER_NAME} 2>/dev/null || true); [ "\$running" != true ]'

[Install]
WantedBy=multi-user.target
EOF
  _systemctl=$(tool_path systemctl)
  "$_systemctl" daemon-reload
  "$_systemctl" enable --now "${CONTAINER_NAME}.service"
  echo "Enabled systemd service ${CONTAINER_NAME} (starts on boot)"
}

enable_boot_autostart() {
  require_service_name
  _manager=$(boot_manager || true)
  case "$_manager" in
    openrc)
      if [ "$runtime" = docker ]; then
        enable_docker_openrc
      else
        enable_container_openrc
      fi
      ;;
    systemd)
      if [ "$runtime" = docker ]; then
        enable_docker_systemd
      else
        enable_container_systemd
      fi
      ;;
    *)
      echo "No OpenRC or systemd found. ${runtime} --restart=always restarts the process only while ${runtime} is running. Enable ${runtime} at boot so Nanite starts after a reboot." >&2
      ;;
  esac
}

install_alpine_ntp

if [ "${TF_NANITE_INSTALL_DRY_RUN:-}" = "1" ]; then
  if [ "$is_http" -eq 1 ]; then
    printf '%s\n' "download $IMAGE && gunzip && $runtime load && $runtime $args \${image_tag}"
  else
    printf '%s\n' "$runtime pull $IMAGE"
    printf '%s\n' "$runtime $args $IMAGE"
  fi
  enable_boot_autostart
  exit 0
fi

if [ "$is_http" -eq 1 ]; then
  load_archive "$IMAGE"
else
  "$runtime" pull "$IMAGE"
fi

# Replace a previous container of this name so a new enrollment token reaches the process.
# The state directory is a volume and is kept. Removal happens after the image is loaded.
"$runtime" rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true

if [ "$is_http" -eq 1 ]; then
  # shellcheck disable=SC2086
  "$runtime" $args "$RUN_TAG"
else
  # shellcheck disable=SC2086
  "$runtime" $args "$IMAGE"
fi

enable_boot_autostart

i=0
while [ "$i" -lt 90 ]; do
  if [ -s "$STATE_DIR/nanite_id" ]; then
    echo "nanite_id=$(cat "$STATE_DIR/nanite_id")"
    exit 0
  fi
  i=$((i + 1))
  sleep 1
done

echo "container started; nanite_id is not in $STATE_DIR yet" >&2
exit 0
