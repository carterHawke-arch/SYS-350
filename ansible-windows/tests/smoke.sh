#!/usr/bin/env bash
# tests/smoke.sh - guest probes for the Ansible and Windows lab (KVM guests).
# usage: bash tests/smoke.sh <student_name> [all|vms|services]
#
# The Windows guests are native KVM VMs on the student's libvirt network, so
# the probes go straight to the guest IPs in the Terraform-generated
# inventory: each VM must be running, WinRM (5985) must answer on both guests,
# the DC must answer DNS (53), Kerberos (88) and LDAP (389), and Ansible must
# log in to both hosts with win_ping.

set -u

STUDENT="${1:-${TF_VAR_student_name:-}}"
[ -n "$STUDENT" ] || { echo "usage: smoke.sh <student_name> [all|vms|services]" >&2; exit 2; }
MODE="${2:-all}"
FAIL=0

HERE="$(cd "$(dirname "$0")" && pwd)"
ANSIBLE_DIR="$HERE/../ansible"
INV="$ANSIBLE_DIR/inventory.ini"
V="virsh -c qemu:///system"

pass() { echo "  OK    $*"; }
fail() { echo "  FAIL  $*"; FAIL=1; }

# tcp_probe HOST PORT -> 0 when the port accepts a TCP connection within 5 s
tcp_probe() { timeout 5 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null; }

# inv_ip HOST -> the ansible_host value for that host in the generated inventory
inv_ip() {
  awk -v h="$1" '$1 == h { for (i = 2; i <= NF; i++) if ($i ~ /^ansible_host=/) { sub(/^ansible_host=/, "", $i); print $i } }' "$INV"
}

check_vms() {
  echo "== Windows guests ($STUDENT) =="
  if [ ! -f "$INV" ]; then
    fail "inventory not found at $INV (run terraform apply)"
    return
  fi
  grep -q "^ad_domain=${STUDENT}.local$" "$INV" \
    && pass "inventory ad_domain is ${STUDENT}.local" \
    || fail "inventory ad_domain is not ${STUDENT}.local"

  declare -A VMHOST=( ["${STUDENT}-win2025core"]=dc ["${STUDENT}-win11"]=client )
  for vm in "${STUDENT}-win2025core" "${STUDENT}-win11"; do
    host="${VMHOST[$vm]}"
    ip="$(inv_ip "$host")"
    state="$($V domstate "$vm" 2>/dev/null)"
    [ "$state" = "running" ] && pass "$vm is running" || fail "$vm state: ${state:-not defined}"
    if [ -z "$ip" ]; then
      fail "$host has no ansible_host in the inventory"
      continue
    fi
    tcp_probe "$ip" 5985 && pass "$host ($ip) WinRM 5985 answers" || fail "$host ($ip) WinRM 5985 closed"
  done

  dcip="$(inv_ip dc)"
  if [ -n "$dcip" ]; then
    for p in 53 88 389; do
      tcp_probe "$dcip" "$p" && pass "dc ($dcip) AD port $p answers" || fail "dc ($dcip) AD port $p closed"
    done
  fi

  if command -v ansible >/dev/null 2>&1; then
    if (cd "$ANSIBLE_DIR" && ansible -i inventory.ini windows -m ansible.windows.win_ping -o); then
      pass "ansible win_ping: dc and client answer pong"
    else
      fail "ansible win_ping failed for at least one host"
    fi
  else
    fail "ansible not found on this host"
  fi
}

case "$MODE" in
  all|vms) check_vms ;;
  services) echo "== services == none in the Windows lab; nothing to probe" ;;
  *) echo "usage: smoke.sh <student_name> [all|vms|services]" >&2; exit 2 ;;
esac

echo
if [ "$FAIL" -eq 0 ]; then
  echo "All smoke tests passed."
else
  echo "Smoke tests FAILED."
fi
exit "$FAIL"
