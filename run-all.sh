#!/bin/bash

bash -e <<'WRAP'
# Simple orchestrator to run workstation script (safe) then server scripts via ssh
WORK_URL="https://raw.githubusercontent.com/codexchangee/rhel-main-machine/main/nfs-server.sh"
SERVERA_URL="https://raw.githubusercontent.com/codexchangee/rhel-setup-script1/main/servera"
SERVERB_URL="https://raw.githubusercontent.com/codexchangee/rhel-setup-scrip2/main/machine2.sh"
HOST_A="servera"
HOST_B="serverb"

TMPDIR="$(mktemp -d /tmp/runall.XXXX)"
trap 'rc=$?; echo "Cleaning $TMPDIR"; rm -rf "$TMPDIR"; exit $rc' EXIT

echo "[run-all] Downloading workstation script..."
curl -fsSL "$WORK_URL" -o "$TMPDIR/work.orig" || { echo "Failed to download workstation script"; exit 2; }

echo "[run-all] Neutralizing reboot and self-delete lines..."
sed -e 's/^\([[:space:]]*\)\(reboot\)/\1#\2/' \
    -e 's/^\([[:space:]]*\)\(shutdown -r.*\)/\1#\2/' \
    -e 's/^\([[:space:]]*\)\(rm -f[[:space:]].*\"\$SELF\".*\)/\1#\2/' \
    -e 's/^\([[:space:]]*\)\(rm[[:space:]].*\"\$0\".*\)/\1#\2/' \
    "$TMPDIR/work.orig" > "$TMPDIR/work.safe"
chmod +x "$TMPDIR/work.safe"

echo "[run-all] Executing workstation script (safe mode) with sudo..."
# run with sudo to get root privileges; output logged
sudo bash -x "$TMPDIR/work.safe" 2>&1 | tee "$TMPDIR/work.log" || echo "[run-all] workstation script exited non-zero (see $TMPDIR/work.log)"

echo "[run-all] Streaming and running server script on $HOST_A..."
ssh -o StrictHostKeyChecking=no root@"$HOST_A" 'bash -s' < <(curl -fsSL "$SERVERA_URL") 2>&1 | tee "$TMPDIR/servera.log" || echo "[run-all] servera run failed (see $TMPDIR/servera.log)"

echo "[run-all] Streaming and running server script on $HOST_B..."
ssh -o StrictHostKeyChecking=no root@"$HOST_B" 'bash -s' < <(curl -fsSL "$SERVERB_URL") 2>&1 | tee "$TMPDIR/serverb.log" || echo "[run-all] serverb run failed (see $TMPDIR/serverb.log)"

echo "[run-all] Done. Logs are in $TMPDIR (they will be removed automatically). If you want to keep them, move them now."
WRAP



# Do NOT reboot workstation. Exit cleanly.
exit 0
