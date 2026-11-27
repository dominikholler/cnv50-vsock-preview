#!/bin/bash
# Report whether the vsock device is live on a VM, and whether the VM was
# restarted. Changes nothing. Run it at every step of modification/README.md
# and compare the outputs: if "VMI created", "pod started" and "guest booted"
# are unchanged, the VM was not restarted.
#
# "VMI VSOCKCID" is the reliable indicator. "guest dev_vsock" is not: RHEL 10
# loads the vsock modules and starts sshd-vsock.socket on the loopback
# transport at boot, so /dev/vsock and a listener exist even with no device.
#
# Usage: modification/check-vsock-state.sh [options] VM [VM...]
#   -n NS        namespace (default: $NS)
#   -i KEY       private SSH key (default: $KEY, else ~/.ssh/vsock_mod)
#   -V VIRTCTL   virtctl with --vsock (default: $VIRTCTL, else ./virtctl-1.10)
#   -u USER      guest user (default: cloud-user)
#   -q           cluster side only, don't log in to the guest
#
# Needs: oc, ssh, a virtctl with --vsock. Never touches ~/.ssh/known_hosts.
set -uo pipefail

NS=${NS:-}
KEY=${KEY:-$HOME/.ssh/vsock_mod}
VIRTCTL=${VIRTCTL:-./virtctl-1.10}
SSHUSER=cloud-user
QUIET=0
while getopts "n:i:V:u:qh" o; do
  case $o in
    n) NS=$OPTARG ;;
    i) KEY=$OPTARG ;;
    V) VIRTCTL=$OPTARG ;;
    u) SSHUSER=$OPTARG ;;
    q) QUIET=1 ;;
    h) sed -n '2,18p' "$0"; exit 0 ;;
    *) sed -n '2,18p' "$0" >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
[ $# -gt 0 ] || { echo "no VM given; try -h" >&2; exit 2; }
[ -n "$NS" ] || { echo "no namespace; use -n or set \$NS" >&2; exit 2; }
command -v oc >/dev/null || { echo "missing: oc" >&2; exit 2; }
[ -x "$VIRTCTL" ] || { echo "not executable: $VIRTCTL (use -V)" >&2; exit 2; }

KH=$(mktemp)
trap 'rm -f "$KH"' EXIT
SSHOPTS=(
  --local-ssh-opts="-o UserKnownHostsFile=$KH"
  --local-ssh-opts="-o GlobalKnownHostsFile=/dev/null"
  --local-ssh-opts="-o StrictHostKeyChecking=accept-new"
  --local-ssh-opts="-o LogLevel=ERROR"
  --local-ssh-opts="-o BatchMode=yes"
  --local-ssh-opts="-o ConnectTimeout=15"
)

# Printed by the guest. Outer quotes are single, so the inner ones reach the
# guest shell untouched.
GUEST_CMD='uptime -s | sed "s/^/booted=/"
{ ls /dev/vsock 2>/dev/null || echo none; } | sed "s|^|dev_vsock=|"
ss -lH --vsock 2>/dev/null | wc -l | sed "s/^/vsock_listeners=/"'

jp() { # jp KIND NAME JSONPATH -> value or "-"
  local v
  v=$(oc get "$1" "$2" -n "$NS" -o jsonpath="$3" 2>/dev/null)
  echo "${v:--}"
}

guest() { # guest VM tcp|vsock -> guest lines, or nothing
  local vm=$1 mode=$2
  if [ "$mode" = vsock ]; then
    timeout 60 "$VIRTCTL" ssh --vsock -i "$KEY" "${SSHOPTS[@]}" \
      -c "$GUEST_CMD" "$SSHUSER@vmi/$vm/$NS" 2>/dev/null
  else
    timeout 60 "$VIRTCTL" ssh -i "$KEY" "${SSHOPTS[@]}" \
      -c "$GUEST_CMD" "$SSHUSER@vmi/$vm/$NS" 2>/dev/null
  fi | tr -d '\r' | grep -E '^(booted|dev_vsock|vsock_listeners)=' || true
}

for vm in "$@"; do
  echo "=== $vm (namespace $NS) ==="
  printf '  VM   autoattachVSOCK : %s\n' "$(jp vm "$vm" '{.spec.template.spec.domain.devices.autoattachVSOCK}')"
  printf '  VM   RestartRequired : %s\n' "$(jp vm "$vm" '{.status.conditions[?(@.type=="RestartRequired")].status}')"
  printf '  VMI  autoattachVSOCK : %s\n' "$(jp vmi "$vm" '{.spec.domain.devices.autoattachVSOCK}')"
  printf '  VMI  VSOCKCID        : %s\n' "$(jp vmi "$vm" '{.status.VSOCKCID}')"
  printf '  VMI  created         : %s\n' "$(jp vmi "$vm" '{.metadata.creationTimestamp}')"
  pod=$(oc get pod -n "$NS" -l kubevirt.io=virt-launcher,vm.kubevirt.io/name="$vm" \
          --field-selector=status.phase=Running \
          -o jsonpath='{.items[0].metadata.name} {.items[0].status.startTime}' 2>/dev/null)
  printf '  pod  started         : %s\n' "${pod:--}"

  if [ "$QUIET" = 1 ]; then echo; continue; fi

  out=$(guest "$vm" vsock); via=vsock
  [ -n "$out" ] || { out=$(guest "$vm" tcp); via=tcp; }
  if [ -z "$out" ]; then
    printf '  guest                : unreachable over vsock and over TCP\n\n'
    continue
  fi
  printf '  guest reached via    : %s\n' "$via"
  while IFS='=' read -r k v; do printf '  guest %-15s: %s\n' "$k" "$v"; done <<<"$out"
  echo
done
