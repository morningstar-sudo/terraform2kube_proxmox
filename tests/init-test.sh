#!/usr/bin/env bash
# Tests that init.sh picks the right action in each situation, using fake commands.
# shellcheck disable=SC2016 # variables in the fake commands expand when they run
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
mkdir -p "$work/bin" "$work/repo/terraform" "$work/home"
cp "$repo/init.sh" "$work/repo/"
export LOG="$work/log" HOME="$work/home" PATH="$work/bin:$PATH"

stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$work/bin/$1"; chmod +x "$work/bin/$1"; }
stub terraform 'case $1 in
  show) cat "$PLAN" ;;
  plan) [[ -z ${PLAN_FAILS:-} ]] ;;
  apply) echo apply >>"$LOG"; [[ -z ${APPLY_FAILS:-} ]] ;;
esac'
stub ansible-playbook 'echo "heal ${*:2}" >>"$LOG"; [[ -z ${HEAL_FAILS:-} ]]'
stub curl '[[ -n ${API_UP:-} && "$*" == *"$API_UP"* ]]'
stub ssh 'echo fake-kubeconfig'

plan() { # plan <action of each VM>...
  printf '%s\n' "$@" | jq -R '{type: "proxmox_virtual_environment_vm", change: {actions: split(",")}}' |
    jq -s '{resource_changes: (. + [{type: "random_id", change: {actions: ["create"]}}]), variables: {
      control_plane_vip: {value: "10.0.0.50"}, control_plane_ips: {value: ["10.0.0.51", "10.0.0.52"]},
      vm_user: {value: "ubuntu"}}}' >"$work/plan.json"
}
export PLAN="$work/plan.json"

failures=0
expect() { # expect <description> <ok|fail> <expected log>
  local got=ok
  : >"$LOG"
  bash "$work/repo/init.sh" >"$work/out" 2>&1 || got=fail
  if [[ $got == "$2" && $(paste -sd'|' "$LOG") == "$3" ]]; then
    echo "ok    $1"
  else
    echo "FAIL  $1: exit=$got (want $2), log=$(paste -sd'|' "$LOG") (want $3)"
    cat "$work/out"
    failures=$((failures + 1))
  fi
}

plan create create create
expect "no terraform.tfvars: stop" fail ""
cp "$repo/terraform/terraform.tfvars.example" "$work/repo/terraform/terraform.tfvars"
expect "token not filled in: stop" fail ""
sed -i 's/REPLACE-WITH-SECRET/abc/' "$work/repo/terraform/terraform.tfvars"

expect "no cluster: build, then check" ok "apply|heal -e heal=false"
[[ -f $HOME/.ssh/id_ed25519.pub && $(cat "$work/repo/kubeconfig") == fake-kubeconfig ]] ||
  { echo "FAIL  must create an SSH key and fetch the kubeconfig"; failures=$((failures + 1)); }
API_UP=10.0.0.52 expect "cluster outside the state: do not build over it" fail ""
APPLY_FAILS=1 expect "build fails: report it" fail "apply"
PLAN_FAILS=1 expect "Proxmox cannot be reached: stop" fail ""

plan no-op no-op no-op
expect "cluster exists: only check and repair" ok "heal "
HEAL_FAILS=1 expect "cluster broken beyond automatic repair: report it" fail "heal "
plan no-op create no-op
expect "one VM deleted from Proxmox: repair, do not build a new cluster" ok "heal "
plan delete,create update no-op
expect "existing VM with changed settings: do not apply" ok "heal "

((failures == 0)) && echo "All tests passed."
exit "$((failures > 0))"
