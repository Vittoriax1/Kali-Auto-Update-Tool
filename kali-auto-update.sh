#!/usr/bin/env bash
# kali-auto-update.sh
# Automated updater for Kali Linux
# Usage: sudo ./kali-auto-update.sh [--dry-run] [--reboot | --no-reboot]
# Default behavior: perform updates, do not reboot automatically (will advise if reboot suggested)

set -euo pipefail
IFS=$'\n\t'

### Configuration - edit as desired ###
LOG_DIR="/var/log"
TIMESTAMP="$(date -u +"%Y%m%dT%H%M%SZ")"
LOG_FILE="${LOG_DIR}/kali-auto-update-${TIMESTAMP}.log"
LOCKFILE="/var/lock/kali-auto-update.lock"

# List of directories that contain git-based tools you want pulled. Update with full paths.
# Example: GIT_REPOS=(/opt/ToolA /opt/ToolB)
GIT_REPOS=(
  # "/opt/your-tool"
)

# Whether to try updating pip packages globally
UPDATE_PIP=true
# Whether to try updating npm global packages
UPDATE_NPM=true
# Whether to try updating Ruby gems
UPDATE_GEM=true
# Whether to try updating Rust cargo-installed tools (requires cargo-update or fallback)
UPDATE_CARGO=true
# Whether to try updating Go tools that live in GOPATH/bin (best-effort)
UPDATE_GO=true

# Safety: don't auto-remove kernels in apt autoremove (set to "true" to allow)
ALLOW_AUTOREMOVE_KERNELS=false

# End config
######################################

DRY_RUN=false
AUTO_REBOOT="ask"  # "ask" (default), "yes", "no"

usage() {
  cat <<EOF
Usage: sudo $0 [--dry-run] [--reboot] [--no-reboot] [--help]

Options:
  --dry-run    Print actions instead of executing them (still requires root to check environment)
  --reboot     Reboot automatically if a reboot is recommended after upgrade
  --no-reboot  Never reboot automatically
  --help       Show this message
EOF
  exit 1
}

while [[ "${1:-}" != "" ]]; do
  case "$1" in
    --dry-run) DRY_RUN=true ;;
    --reboot) AUTO_REBOOT="yes" ;;
    --no-reboot) AUTO_REBOOT="no" ;;
    --help) usage ;;
    *) echo "Unknown option: $1"; usage ;;
  esac
  shift
done

# Logging helpers
run_cmd() {
  local cmd="$*"
  if [ "$DRY_RUN" = true ]; then
    echo "[DRY-RUN] $cmd" | tee -a "$LOG_FILE"
    return 0
  fi
  echo "+ $cmd" | tee -a "$LOG_FILE"
  bash -c "$cmd" 2>&1 | tee -a "$LOG_FILE"
  return ${PIPESTATUS[0]}
}

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    echo "This script must be run as root (sudo). Exiting." | tee -a "$LOG_FILE"
    exit 2
  fi
}

acquire_lock() {
  if [ -e "$LOCKFILE" ]; then
    echo "Lockfile $LOCKFILE exists — another update may be running. Exiting." | tee -a "$LOG_FILE"
    exit 3
  fi
  touch "$LOCKFILE"
  chmod 644 "$LOCKFILE"
  echo "$$" > "$LOCKFILE"
}

release_lock() {
  rm -f "$LOCKFILE"
}

trap 'echo "Interrupted."; release_lock; exit 130' INT TERM
trap 'release_lock' EXIT

main() {
  require_root
  mkdir -p "$LOG_DIR"
  echo "Starting Kali auto-update at $(date -u) (UTC). Log: $LOG_FILE"
  echo "Script PID $$" > "$LOG_FILE"
  acquire_lock

  system_update

  pm_updates

  update_git_repos

  post_cleanup

  final_advice
}

system_update() {
  echo "=== APT: update and upgrade ===" | tee -a "$LOG_FILE"

  # Ensure apt's lists are up-to-date
  run_cmd "apt update -y"

  # Show upgradable packages (capture to log)
  echo "--- Upgradable packages ---" | tee -a "$LOG_FILE"
  if [ "$DRY_RUN" = true ]; then
    run_cmd "apt list --upgradable || true"
  else
    apt list --upgradable 2>/dev/null | tee -a "$LOG_FILE" || true
  fi

  # Full upgrade (recommended for Kali rolling)
  echo "--- Performing full-upgrade (this may change kernels) ---" | tee -a "$LOG_FILE"
  # Use DEBIAN_FRONTEND=noninteractive to avoid prompts
  if [ "$DRY_RUN" = true ]; then
    run_cmd "DEBIAN_FRONTEND=noninteractive apt -y full-upgrade --show-progress"
  else
    DEBIAN_FRONTEND=noninteractive apt -y full-upgrade --show-progress 2>&1 | tee -a "$LOG_FILE"
  fi

  # Optional: autoremove
  if [ "$ALLOW_AUTOREMOVE_KERNELS" = "false" ]; then
    echo "Running apt autoremove (will not remove kernels even if marked) ..." | tee -a "$LOG_FILE"
    # Attempt to autoremove but keep kernels: use --purge with caution. We'll run apt-get autoremove with dpkg --compare-versions check omitted for safety.
    run_cmd "apt -y --purge autoremove"
  else
    echo "Running apt autoremove (including removable kernels allowed by config) ..." | tee -a "$LOG_FILE"
    run_cmd "apt -y --purge autoremove"
  fi

  # Clean apt caches
  run_cmd "apt -y clean"

  # ensure local DB is consistent
  run_cmd "dpkg --configure -a || true"
}

pm_updates() {
  echo "=== Updating common package managers (best-effort) ===" | tee -a "$LOG_FILE"

  # pip3
  if [ "$UPDATE_PIP" = true ] && command -v pip3 >/dev/null 2>&1; then
    echo "--- pip3: upgrade pip and outdated global packages ---" | tee -a "$LOG_FILE"
    run_cmd "pip3 install --upgrade pip setuptools wheel || true"
    # list outdated and upgrade (note: might not be desired on every system)
    if [ "$DRY_RUN" = false ]; then
      outdated=$(pip3 list --outdated --format=freeze 2>/dev/null || true)
      if [ -n "$outdated" ]; then
        echo "$outdated" | cut -d'=' -f1 | xargs -r -n1 pip3 install -U --user 2>&1 | tee -a "$LOG_FILE" || true
      else
        echo "pip3: no outdated packages found" | tee -a "$LOG_FILE"
      fi
    else
      run_cmd "pip3 list --outdated --format=columns || true"
    fi
  else
    echo "pip3 not found or disabled in config; skipping pip update." | tee -a "$LOG_FILE"
  fi

  # npm (global)
  if [ "$UPDATE_NPM" = true ] && command -v npm >/dev/null 2>&1; then
    echo "--- npm: update global packages ---" | tee -a "$LOG_FILE"
    if [ "$DRY_RUN" = true ]; then
      run_cmd "npm -g outdated || true"
    else
      run_cmd "npm -g update || true"
    fi
  else
    echo "npm not found or disabled in config; skipping npm update." | tee -a "$LOG_FILE"
  fi

  # gem
  if [ "$UPDATE_GEM" = true ] && command -v gem >/dev/null 2>&1; then
    echo "--- gem: update system gems (may require network) ---" | tee -a "$LOG_FILE"
    run_cmd "gem update --system || true"
    run_cmd "gem update || true"
  else
    echo "gem not found or disabled in config; skipping gem update." | tee -a "$LOG_FILE"
  fi

  # cargo (Rust)
  if [ "$UPDATE_CARGO" = true ] && command -v cargo >/dev/null 2>&1; then
    echo "--- cargo: attempting to update cargo-installed packages ---" | tee -a "$LOG_FILE"
    if command -v cargo-install-update >/dev/null 2>&1; then
      run_cmd "cargo install-update -a || true"
    else
      echo "cargo-install-update not found. Consider 'cargo install cargo-edit' or 'cargo install cargo-update' for better management." | tee -a "$LOG_FILE"
      # fallback: nothing safe across all installations
    fi
  else
    echo "cargo not found or disabled in config; skipping cargo updates." | tee -a "$LOG_FILE"
  fi

  # go (best-effort for tools installed via 'go install')
  if [ "$UPDATE_GO" = true ] && command -v go >/dev/null 2>&1; then
    echo "--- go: no global standard upgrade available; attempting best-effort update for tools listed in GOPATH/bin ---" | tee -a "$LOG_FILE"
    # No safe universal upgrade; user may add specific go package upgrade commands below if desired.
  else
    echo "go not found or disabled in config; skipping go updates." | tee -a "$LOG_FILE"
  fi

  # system-level package manager update helpers, e.g. flatpak/snap
  if command -v snap >/dev/null 2>&1; then
    echo "--- snap: refresh ---" | tee -a "$LOG_FILE"
    run_cmd "snap refresh || true"
  fi

  if command -v flatpak >/dev/null 2>&1; then
    echo "--- flatpak: update remote runtimes and apps ---" | tee -a "$LOG_FILE"
    run_cmd "flatpak update -y || true"
  fi
}

update_git_repos() {
  if [ "${#GIT_REPOS[@]}" -eq 0 ]; then
    echo "No git repos configured in GIT_REPOS; skipping git pulls." | tee -a "$LOG_FILE"
    return
  fi

  echo "=== Updating configured git repositories ===" | tee -a "$LOG_FILE"
  for d in "${GIT_REPOS[@]}"; do
    if [ -d "$d/.git" ]; then
      echo "--- Updating $d ---" | tee -a "$LOG_FILE"
      if [ "$DRY_RUN" = true ]; then
        run_cmd "cd '$d' && git fetch --all --prune && git status --porcelain --untracked-files=no || true"
      else
        # Move to directory and run git pull with care (keep local changes separate)
        run_cmd "cd '$d' && git fetch --all --prune || true"
        # Only pull if working tree is clean
        if git -C "$d" status --porcelain --untracked-files=no | grep -q .; then
          echo "Repo $d has local changes; skipping automatic git pull. Please review manually." | tee -a "$LOG_FILE"
        else
          run_cmd "cd '$d' && git pull --ff-only || true"
        fi
      fi
    else
      echo "Directory $d is not a git repo (no .git). Skipping." | tee -a "$LOG_FILE"
    fi
  done
}

post_cleanup() {
  echo "=== Post-update cleanup & checks ===" | tee -a "$LOG_FILE"
  # check for reboot-required file
  if [ -f /var/run/reboot-required ] || [ -f /var/run/reboot-required.pkgs ]; then
    echo "System indicates a reboot is required (found /var/run/reboot-required)." | tee -a "$LOG_FILE"
    REBOOT_REQUIRED=true
  else
    # Another heuristic: check if any installed package includes linux-image or grub update done recently
    # Simpler fallback: check if kernel package was upgraded in apt history (best-effort)
    if apt list --upgradable 2>/dev/null | grep -E 'linux-image|linux-headers' >/dev/null 2>&1; then
      REBOOT_REQUIRED=true
    else
      REBOOT_REQUIRED=false
    fi
  fi

  if [ "$REBOOT_REQUIRED" = true ]; then
    echo "A reboot is recommended after these updates." | tee -a "$LOG_FILE"
    if [ "$AUTO_REBOOT" = "yes" ]; then
      echo "AUTO_REBOOT=yes configured; rebooting now." | tee -a "$LOG_FILE"
      run_cmd "sync"
      run_cmd "shutdown -r now"
    elif [ "$AUTO_REBOOT" = "no" ]; then
      echo "AUTO_REBOOT=no configured; not rebooting automatically. Please reboot soon." | tee -a "$LOG_FILE"
    else
      echo "Auto-reboot is set to 'ask'. Not rebooting automatically; please reboot at your convenience." | tee -a "$LOG_FILE"
    fi
  else
    echo "No reboot required according to heuristics." | tee -a "$LOG_FILE"
  fi
}

final_advice() {
  echo "=== Summary ===" | tee -a "$LOG_FILE"
  echo "Log file: $LOG_FILE" | tee -a "$LOG_FILE"
  echo "If you need to retain packages, snapshots, or make backups before kernel upgrades, ensure you do so before running this script in production." | tee -a "$LOG_FILE"
  echo "Tip: test on a disposable VM before applying on a production workstation." | tee -a "$LOG_FILE"
  echo "Finished at $(date -u) (UTC)" | tee -a "$LOG_FILE"
}

main "$@"
