#!/usr/bin/env bash
# SteamOS Streaming LXC - build Sunshine stable + packetsize backport.
#
# Run INSIDE the container (as root): pct exec CTID -- bash < this-file, or
# copy it in and execute. Produces /opt/sunshine/<tag>-packetsize and (unless
# --build-only) points the `current` symlink at it and restarts Sunshine.
#
# WHY THIS EXISTS (2026-08): the `packetsize` option (cap UDP video payload
# below a VPN/tunnel path MTU) only exists in Sunshine >= 2026.7xx, but every
# such prerelease has a broken wlroots capture against sway 0.20 ("Frame
# capture failed" at stream time) and the portal capture alternative pays a
# framerate/latency tax. This script therefore builds the last known-good
# stable with the single upstream packetsize commit cherry-picked on top.
#
# TEMPORARY BY DESIGN: once a stable release ships with both packetsize and
# working wlroots capture, update the installer's Sunshine pin instead and
# delete this script. Roll back any time with:
#   ln -sfn /opt/sunshine/<stock-version> /opt/sunshine/current
#   systemctl restart sunshine
set -euo pipefail

# Pinned recipe - update tag and commit together, and re-verify the
# cherry-pick still applies cleanly.
SUNSHINE_TAG="v2026.516.143833"
# feat(rtsp): add option to limit packetsize for clients that cannot
# configure it (#5153)
PACKETSIZE_COMMIT="3a69acefa0e4c1a6b84c45ba3bc4c68323155693"
SUNSHINE_REPO="https://github.com/LizardByte/Sunshine"

VERSION="${SUNSHINE_TAG#v}-packetsize"
PREFIX="/opt/sunshine/${VERSION}"
SRC_DIR="/root/sunshine-src"
BUILD_ONLY=0
[[ "${1:-}" == "--build-only" ]] && BUILD_ONLY=1

msg() { echo "[build-sunshine] $1"; }
die() {
  echo "[build-sunshine] ERROR: $1" >&2
  exit 1
}

[[ -r /etc/steamos-streaming-release ]] || die "run this inside the SteamOS Streaming container"
[[ "$(id -u)" -eq 0 ]] || die "run as root"

msg "Installing build dependencies"
pacman -S --noconfirm --needed \
  avahi curl libayatana-appindicator libcap libdrm libevdev libmfx libnotify \
  libpipewire libpulse libva libx11 libxcb libxfixes libxrandr libxtst \
  miniupnpc numactl openssl opus vulkan-icd-loader which \
  cmake git make gcc nodejs npm pkgconf python-jinja python-setuptools shaderc \
  >/dev/null

if [[ -d "$SRC_DIR/.git" ]]; then
  msg "Reusing source clone at ${SRC_DIR}"
  git -C "$SRC_DIR" fetch -q origin "$SUNSHINE_TAG" "$PACKETSIZE_COMMIT" 2>/dev/null || true
else
  msg "Cloning Sunshine (blobless)"
  rm -rf "$SRC_DIR"
  git clone -q --filter=blob:none "$SUNSHINE_REPO" "$SRC_DIR"
fi

cd "$SRC_DIR"
git checkout -qf "$SUNSHINE_TAG"
git cherry-pick --abort 2>/dev/null || true
msg "Cherry-picking packetsize commit ${PACKETSIZE_COMMIT:0:8}"
git -c user.email=build@local -c user.name=build cherry-pick "$PACKETSIZE_COMMIT" ||
  die "cherry-pick no longer applies cleanly - the recipe needs updating"
msg "Initializing submodules"
git submodule update --init --recursive --depth 1 >/dev/null 2>&1

msg "Configuring (prefix ${PREFIX})"
export BUILD_VERSION="$VERSION" BRANCH=master COMMIT="${PACKETSIZE_COMMIT:0:8}"
rm -rf build
# GLAD_SKIP_PIP_INSTALL: glad's dependency check imports pkg_resources,
# which modern setuptools no longer provides; without the skip it falls into
# a PEP-668-forbidden pip install and configuration fails (python >= 3.12).
cmake -S . -B build -Wno-dev \
  -D CMAKE_BUILD_TYPE=Release \
  -D BUILD_DOCS=OFF -D BUILD_WERROR=OFF -D BUILD_TESTS=OFF \
  -D GLAD_SKIP_PIP_INSTALL=ON \
  -D CMAKE_INSTALL_PREFIX="${PREFIX}/usr" \
  -D SUNSHINE_EXECUTABLE_PATH="${PREFIX}/usr/bin/sunshine" \
  -D SUNSHINE_ASSETS_DIR=share/sunshine \
  -D SUNSHINE_ENABLE_CUDA=OFF -D CUDA_FAIL_ON_MISSING=OFF >/dev/null

msg "Building (this takes a while)"
cmake --build build -j"$(nproc)" >/dev/null

msg "Installing to ${PREFIX}"
rm -rf "$PREFIX"
cmake --install build >/dev/null
cat >"${PREFIX}/AppRun" <<APPRUN_EOF
#!/usr/bin/env bash
# Custom-built Sunshine: ${SUNSHINE_TAG} + packetsize backport (${PACKETSIZE_COMMIT:0:8}).
exec ${PREFIX}/usr/bin/sunshine "\$@"
APPRUN_EOF
chmod 0755 "${PREFIX}/AppRun"
[[ -x "${PREFIX}/usr/bin/sunshine" ]] || die "install tree incomplete"

if [[ "$BUILD_ONLY" -eq 1 ]]; then
  msg "Build complete (--build-only): activate with"
  msg "  ln -sfn ${PREFIX} /opt/sunshine/current && systemctl restart sunshine"
  exit 0
fi

msg "Switching /opt/sunshine/current and restarting Sunshine"
systemctl stop sunshine
ln -sfn "$PREFIX" /opt/sunshine/current
systemctl start sunshine
sleep 8
systemctl is-active --quiet sunshine || die "sunshine failed to start - roll back the current symlink"
if journalctl -u sunshine --since -1min --no-pager | grep -q "Unrecognized configurable option \[packetsize\]"; then
  die "running build does not consume packetsize - wrong binary active?"
fi
journalctl -u sunshine --since -1min --no-pager | grep -m1 "Sunshine version"
msg "Done. Set 'packetsize = <bytes>' in sunshine.conf (e.g. 1376 for a 1420-MTU tunnel)."
