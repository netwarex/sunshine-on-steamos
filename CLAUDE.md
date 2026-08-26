# CLAUDE.md

Guidance for working on the SteamOS Streaming LXC installer. User-facing
documentation lives in README.md — keep the two in sync when behavior changes.

## What this is

A community-scripts-style installer (`ct/` + `install/` layout)
that creates a privileged Arch Linux LXC on a Proxmox VE host running Steam
Gaming Mode (gamescope) with native Sunshine, streamed to Moonlight clients.
Optional: KDE Plasma Desktop Mode, Decky Loader + NonSteamLaunchers,
multi-GPU selector.

**Hardware focus: AMD GPUs only** (amdgpu driver, VA-API encode via
radeonsi) — integrated or discrete. Intel/NVIDIA are not supported and new
code should not silently pretend otherwise. Beyond that, stay
hardware-generic: detect capabilities at install time (PCI IDs, VRAM,
P-cores, render nodes); never hardcode device paths, node numbers, or model
names of any specific machine.

## Repo layout (community-scripts style)

- `ct/sunshine-on-steamos.sh` — host-side logic: container creation,
  device access, repair/update/diagnose entry points. Delivers the container
  installer from the local `install/` file (repo checkout) or
  `INSTALL_SOURCE_URL` (published release).
- `install/sunshine-on-steamos-install.sh` — the container-side installer
  (runs inside the CT for both install and repair). Nothing in it expands on
  the host; values cross the boundary only via
  `/etc/steamos-streaming-release`, pushed by the host script.
- `build-sunshine-packetsize.sh` — companion tool (see its header; temporary
  by design).
- `README.md` — user documentation, including the "why" behind
  non-obvious defaults.

## Architecture in one paragraph

The host script creates the CT (privileged, `nesting=1`), maps GPU render
nodes, `/dev/uinput`, `/dev/uhid` and `/dev/input`, then pushes and runs the
payload. Inside the container: `steamos-streaming.target` groups the units —
a display server (`steamos-wayland.service`, headless sway, the default; or
`steamos-xorg.service`, dummy-driver legacy fallback),
`steamos-session.service` (gamescope + Steam via a dispatcher that also hosts
Desktop Mode), and `sunshine.service` (AppImage, VA-API). Helper scripts live
in `/usr/local/lib/steamos-streaming/`; user commands (`set-display-mode`,
`set-display-server`, `set-gpu`, `steamos-session-select`,
`steamos-streaming-diagnose|repair|update|config|logs`) are in
`/usr/local/bin` / `/usr/local/sbin` **with `/usr/bin` symlinks** — `pct exec`
resolves against a minimal PATH that lacks `/usr/local/*`.

## Conventions (enforced by history, not tooling)

- **Shellcheck-clean** (v0.10.0), all scripts:
  `shellcheck ct/sunshine-on-steamos.sh install/sunshine-on-steamos-install.sh build-sunshine-packetsize.sh`
  Nested heredocs (scripts the install file writes into the container) are
  NOT analyzed by that pass — extract and check them separately when editing
  one.
- Payload is **pure bash + coreutils + jq**; do not add a python or other
  runtime dependency.
- Every user-tunable setting is a `var_*` env default + (usually) an advanced
  whiptail dialog; unattended installs pass `var_*` in the environment.
- `/etc/steamos-streaming-release` is **sourced by bash** in many scripts:
  always double-quote values (GPU names contain parentheses/spaces). New keys
  need a default in the payload and add-if-missing handling in `repair_mode`
  (older containers won't have them).
- `repair` must stay **idempotent** and preserve `/home/deck`, Sunshine
  pairing and game data. Anything the installer writes, repair must be able
  to rewrite; runtime patches to third-party files (e.g. the NSL plugin) are
  reapplied by repair since upstream updates overwrite them.
- Bump `INSTALLER_VERSION` (semver-ish) with behavior changes.
- Explicit `msg_error; exit 1` paths bypass the ERR trap — cleanup runs from
  an EXIT trap that must preserve the exit code.

## Recurring traps (generic, learned the hard way)

- DRM node numbers (`renderD128`, `card0`) are **not stable** across GPU
  attach/detach/reset or driver rebinds, and `by-path` shifts with bus
  renumbering. The multi-GPU selector pins names by PCI ID via udev; never
  reintroduce hardcoded node paths in units or configs.
- The compositor, gamescope, games and the encoder must land on the **same
  GPU** (`WLR_RENDER_DRM_DEVICE`, `MESA_VK_DEVICE_SELECT`, `DRI_PRIME`,
  Sunshine `adapter_name`); a mismatch fails Vulkan surface creation and
  crash-loops the session into its start limit (then `systemctl reset-failed`
  is required — PartOf propagation does not revive a start-limited unit).
- gamescope builds its clients' XKB keymap from `XKB_DEFAULT_*` env, not from
  the compositor's layout.
- Proton's pressure-vessel sandbox hides non-Steam-library paths; `/games`
  is exposed via `STEAM_COMPAT_MOUNTS` in both session wrappers.
- exFAT/NTFS game disks cannot hold Wine prefixes (no symlinks) or pass
  Epic-style ACL set-and-verify checks (Wine persists ACLs as `user.wine.sd`
  xattrs; FAT-family has none — the failure signature is EGL's "Authorize
  success without gaining access" / DP-07). Prefixes and caches stay on the
  container's native filesystem (`setup-game-library` binds); `/games`
  itself is served by `steamos-games-mount.service` from a hidden raw mount —
  a plain bind on POSIX filesystems, the patched `fuse_xattrs` sidecar shim
  on FAT-family (xattrs in hidden `.xattr` files, chmod faked). Crash
  cleanup must detect dead FUSE endpoints via the mount table (`findmnt`) —
  `stat`/`mountpoint(1)` themselves fail ENOTCONN on them.
- Inside an LXC: no VT semantics (`LIBSEAT_BACKEND=noop`), no setcap
  (use `AmbientCapabilities`), pacman ≥ 7 needs its download sandbox disabled,
  and the container runs its own udevd (host `/run/udev` bind is empty).
- Steam's `-steamos3` mode needs the SteamOS shims (fake
  `steamos-update` etc.) and NetworkManager (it reads network state over
  D-Bus from NM only).

## Testing without a Proxmox host

`bash -n` + shellcheck cover most edits. For flow testing, stub the Proxmox
CLI (`pct`, `pveam`, `pvesm`, `pvesh`) and `whiptail` on PATH with a fake GPU
sysfs tree; drive the installer with `var_*` env and `script -qec` for the
TTY guard (unattended pattern). Validate on real hardware before release:
`diagnose` must pass all checks after install AND after a container reboot,
and watch `NRestarts` — point-in-time health checks have passed during live
crash loops before.
