#!/bin/bash
# run-all.sh -- Orchestrator to run workstation script locally (safe mode),
# then run server scripts on servera and serverb via root SSH (key-based).
set -euo pipefail
IFS=$'\n\t'

# ----------------- CONFIG: edit if your raw URLs / hostnames differ -----------------
WORK_URL="https://raw.githubusercontent.com/codexchangee/rhel-main-machine/main/nfs-server.sh"
SERVERA_URL="https://raw.githubusercontent.com/codexchangee/rhel-setup-script1/main/servera"
SERVERB_URL="https://raw.githubusercontent.com/codexchangee/rhel-setup-scrip2/main/machine2.sh"
HOST_A="servera"
HOST_B="serverb"

# If password automation is desired for initial key copy, export these before running:
# export SERVERA_PASS=redhat
# export SERVERB_PASS=redhat
# -----------------------------------------------------------------------------------

# temp dir for logs and downloads
TMPDIR="$(mktemp -d /tmp/runall.XXXX)"
trap 'rm -rf "$TMPDIR"' EXIT

log() { echo "[$(date +'%H:%M:%S')] $*"; }

# ensure running as student (or at least with sudo available)
if [ "$(id -un)" != "student" ]; then
  log "Warning: recommended to run as 'student' user (who has sudo). Continuing anyway."
fi

# re-run as sudo/root when necessary for privileged operations
run_as_root() { sudo bash -c "$*"; }

# Replace lines that reboot or remove the script so workstation won't reboot/delete itself
neutralize_script() {
  local src="$1" dst="$2"
  sed -e 's/^\([[:space:]]*\)\(reboot\)/\1#\2/' \
      -e 's/^\([[:space:]]*\)\(shutdown -r.*\)/\1#\2/' \
      -e 's/^\([[:space:]]*\)\(rm -f -- "\$SELF".*\)/\1#\2/' \
      -e 's/^\([[:space:]]*\)\(rm -- "\$0".*\)/\1#\2/' \
      "$src" > "$dst"
  chmod +x "$dst"
}

# ensure student's public key exists and try to install it into root@host (for passwordless root SSH)
# Attempts (in order):
# 1) if root@host already accepts key, nothing done
# 2) if SSH_AUTH_SOCK or local key exists, tries ssh-copy-id (interactive or with sshpass if env var present)
ensure_root_key_on_host() {
  local host="$1"
  local pass_env="$2"   # name of env var holding password (e.g. SERVERA_PASS) or empty

  # quick test: can we SSH as root using keys?
  if ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no root@"$host" 'echo ok' >/dev/null 2>&1; then
    log "Key-based root SSH already works for root@$host"
    return 0
  fi

  # Ensure we have a public key for student
  local pubkey
  if [ -f "$HOME/.ssh/id_rsa.pub" ]; then
    pubkey="$HOME/.ssh/id_rsa.pub"
  elif [ -f "$HOME/.ssh/id_ed25519.pub" ]; then
    pubkey="$HOME/.ssh/id_ed25519.pub"
  else
    log "No SSH key found in $HOME/.ssh — generating one (no passphrase)."
    ssh-keygen -t ed25519 -f "$HOME/.ssh/id_ed25519" -N "" >/dev/null 2>&1 || ssh-keygen -t rsa -f "$HOME/.ssh/id_rsa" -N "" >/dev/null 2>&1
    if [ -f "$HOME/.ssh/id_ed25519.pub" ]; then pubkey="$HOME/.ssh/id_ed25519.pub"; fi
    if [ -f "$HOME/.ssh/id_rsa.pub" ] && [ -z "${pubkey:-}" ]; then pubkey="$HOME/.ssh/id_rsa.pub"; fi
  fi

  if [ -z "${pubkey:-}" ]; then
    log "Failed to create/find a public key. Cannot bootstrap key-based login to $host."
    return 1
  fi

  # Try ssh-copy-id normally (will prompt for password if needed)
  if command -v ssh-copy-id >/dev/null 2>&1; then
    if [ -n "${!pass_env:-}" ] && command -v sshpass >/dev/null 2>&1; then
      log "Using sshpass to copy key to root@$host (non-interactive)"
      sshpass -p "${!pass_env}" ssh-copy-id -o StrictHostKeyChecking=no -i "$pubkey" root@"$host" >/dev/null 2>&1 || true
    else
      log "Attempting ssh-copy-id to root@$host (you may be prompted for password)..."
      ssh-copy-id -o StrictHostKeyChecking=no -i "$pubkey" root@"$host" || true
    fi
  else
    # fallback: append key via ssh with password (using sshpass if available)
    if command -v sshpass >/dev/null 2>&1 && [ -n "${!pass_env:-}" ]; then
      log "Using sshpass to install key to root@$host"
      sshpass -p "${!pass_env}" ssh -o StrictHostKeyChecking=no root@"$host" "mkdir -p /root/.ssh && chmod 700 /root/.ssh && cat >> /root/.ssh/authorized_keys" < "$pubkey" || true
    else
      log "ssh-copy-id not available. Try manually copy $pubkey -> /root/.ssh/authorized_keys on $host (password root:$pass_env if provided)."
      return 1
    fi
  fi

  # verify
  if ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no root@"$host" 'echo ok' >/dev/null 2>&1; then
    log "Successfully enabled key-based root SSH for root@$host"
    return 0
  else
    log "Failed to enable key-based root SSH for root@$host"
    return 1
  fi
}

# Run remote script as root on host using key-based SSH (falls back to interactive password if needed)
run_remote_script() {
  local host="$1"; shift
  local url="$1"; shift
  log "Running remote script on $host from $url"
  ssh -o StrictHostKeyChecking=no root@"$host" 'bash -s' < <(curl -fsSL "$url")
}

# MAIN FLOW
log "Starting orchestrator"

# STEP A: download workstation script and neutralize reboot/self-delete
work_orig="$TMPDIR/work_orig.sh"
work_safe="$TMPDIR/work_safe.sh"
log "Downloading workstation script from $WORK_URL"
if ! curl -fsSL "$WORK_URL" -o "$work_orig"; then
  log "ERROR: cannot download workstation script $WORK_URL"
  exit 2
fi
log "Neutralizing reboot/self-delete lines in workstation script (so workstation won't reboot)"
neutralize_script "$work_orig" "$work_safe"

# Run workstation script with sudo (student has sudo). We run via sudo to ensure privileges.
log "Running workstation script (safe mode) — this will NOT reboot workstation"
if sudo bash -x "$work_safe" |& tee "$TMPDIR/work_out.log"; then
  log "Workstation script executed (check $TMPDIR/work_out.log)"
else
  log "Workstation script returned non-zero (see $TMPDIR/work_out.log), continuing to servers..."
fi

# STEP B: ensure key-based root SSH is available to servers, copying student's pubkey if necessary.
log "Ensuring key-based root SSH for $HOST_A and $HOST_B"
ensure_root_key_on_host "$HOST_A" "SERVERA_PASS" || log "Warning: key bootstrap failed for $HOST_A — you may be prompted for password during SSH"
ensure_root_key_on_host "$HOST_B" "SERVERB_PASS" || log "Warning: key bootstrap failed for $HOST_B — you may be prompted for password during SSH"

# STEP C: run server scripts (they may reboot themselves)
log "Executing serverA script on $HOST_A"
if ! run_remote_script "$HOST_A" "$SERVERA_URL" |& tee "$TMPDIR/servera_out.log"; then
  log "ServerA script had errors (see $TMPDIR/servera_out.log)"
else
  log "ServerA script executed (see $TMPDIR/servera_out.log)"
fi

log "Executing serverB script on $HOST_B"
if ! run_remote_script "$HOST_B" "$SERVERB_URL" |& tee "$TMPDIR/serverb_out.log"; then
  log "ServerB script had errors (see $TMPDIR/serverb_out.log)"
else
  log "ServerB script executed (see $TMPDIR/serverb_out.log)"
fi

log "All done. Temporary logs are in $TMPDIR (they will be removed when this script exits)."
log "If you want to keep logs, move them out of $TMPDIR before logout."

run_remote_script() {
  local host="$1"; shift
  local url="$1"; shift
  local logf="$TMPDIR/run_${host}_$(date +%s).log"
  echo "[run-all] running remote script on $host from $url (log: $logf)"

  # Method A: stream script from workstation to server (best when server has no internet)
  {
    set -o pipefail
    ssh -o BatchMode=yes -o StrictHostKeyChecking=no root@"$host" 'bash -s' < <(curl -fsSL "$url")
  } >"$logf" 2>&1 || {
    echo "[run-all] streaming execution failed; trying interactive ssh (with possible key prompt). See $logf"
    # Give verbose info for debugging
    ssh -vvv -o StrictHostKeyChecking=no root@"$host" 'bash -s' < <(curl -fsSL "$url") >>"$logf" 2>&1 || {
      echo "[run-all] remote run failed for $host, see $logf"
      return 1
    }
  }
  echo "[run-all] remote run finished for $host (log: $logf)"
  return 0
}


# Do NOT reboot workstation. Exit cleanly.
exit 0
