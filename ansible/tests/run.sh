#!/usr/bin/env bash
# Tests when heal.yml rebuilds a node and when it must not, using fake commands. No cluster needed.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'kill "$api_pid" 2>/dev/null || true; rm -rf "$work"' EXIT
mkdir "$work/bin"
export LOG="$work/log" NODES="$work/nodes.json" EXTRA_CHANGE="" HEAL_ENABLED=true
export PATH="$work/bin:$PATH" ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False

cat >"$work/bin/terraform" <<'STUB'
#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
log = lambda s: open(os.environ["LOG"], "a").write(s + "\n")
state = os.environ["LOG"] + ".plan"
if args[0] == "output":
    ip = "127.0.0.1"
    nodes = {f"k8s-cp-{i}": {"ip": ip, "role": "control-plane"} for i in (1, 2, 3)}
    nodes |= {f"k8s-worker-{i}": {"ip": ip, "role": "worker"} for i in (1, 2)}
    print(json.dumps({"nodes": {"value": nodes}, "vm_user": {"value": "me"}}))
elif args[0] == "console":
    settings = {"heal": os.environ["HEAL_ENABLED"] == "true", "minutes": 5, "key": "/dev/null"}
    print(json.dumps(json.dumps(settings)))
elif args[0] == "plan":
    targets = [a[8:] for a in args if a.startswith("-target=")]
    log("plan " + " ".join(targets))
    json.dump(targets, open(state, "w"))
elif args[0] == "show":
    touched = json.load(open(state)) + [x for x in [os.environ["EXTRA_CHANGE"]] if x]
    changes = [{"address": a, "change": {"actions": ["delete", "create"]}} for a in touched]
    changes.append({"address": "other", "change": {"actions": ["no-op"]}})
    print(json.dumps({"resource_changes": changes}))
else:
    log(args[0])
STUB
cat >"$work/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
[[ -n ${REMOTE:-} ]] || { echo "kubectl ran on the controller, not on a node" >&2; exit 1; }
case "$*" in
  "get nodes"*) cat "$NODES" ;;
  *"member list"*) for i in 1 2 3; do echo "id$i, started, k8s-cp-$i, https://a, https://b, false"; done ;;
  *"member remove"*) echo "etcd remove ${*: -1}" >>"$LOG" ;;
  "delete node"*) echo "delete $3" >>"$LOG" ;;
esac
STUB
# Fake ssh: runs the remote command here, marked as REMOTE. Ansible sends modules through stdin.
cat >"$work/bin/ssh" <<'STUB'
#!/usr/bin/env bash
REMOTE=1 exec bash -c "${*: -1}"
STUB
export ANSIBLE_PIPELINING=True
# shellcheck disable=SC2016 # $LOG expands when the fake command runs
printf '#!/usr/bin/env bash\necho upload-certs >>"$LOG"\n' >"$work/bin/kubeadm"
chmod +x "$work"/bin/*

# Fake API server on 127.0.0.1:6443
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost \
  -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
python3 - "$work" <<'API' &
import http.server, ssl, sys
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.end_headers(); self.wfile.write(b"ok")
    def log_message(self, *args): pass
server = http.server.HTTPServer(("127.0.0.1", 6443), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(sys.argv[1] + "/cert.pem", sys.argv[1] + "/key.pem")
server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
API
api_pid=$!

# nodes <node>=<minutes NotReady|missing>... ; nodes not listed are Ready
nodes() {
  python3 - "$@" >"$NODES" <<'PY'
import json, sys
from datetime import datetime, timedelta, timezone
bad = dict(a.split("=") for a in sys.argv[1:])
items = []
for name in ["k8s-cp-1", "k8s-cp-2", "k8s-cp-3", "k8s-worker-1", "k8s-worker-2"]:
    if bad.get(name) == "missing": continue
    since = datetime.now(timezone.utc) - timedelta(minutes=int(bad.get(name, 60)))
    items.append({"metadata": {"name": name}, "status": {"conditions": [
        {"type": "MemoryPressure", "status": "False"},
        {"type": "Ready", "status": "Unknown" if name in bad else "True",
         "lastTransitionTime": since.strftime("%Y-%m-%dT%H:%M:%SZ")}]}})
print(json.dumps({"items": items}))
PY
}

failures=0
# expect <description> <ok|fail> <expected log> [ansible arguments...]
expect() {
  local name=$1 want=$2 want_log=$3 got=ok; shift 3
  : >"$LOG"
  ansible-playbook "$here/../heal.yml" -e ansible_become=false \
    -e ansible_python_interpreter="$(command -v python3)" -e terraform_dir="$work" \
    "$@" >"$work/out" 2>&1 || got=fail
  if [[ $got == "$want" && $(paste -sd'|' "$LOG") == "$want_log" ]]; then
    echo "ok    $name"
  else
    echo "FAIL  $name: exit=$got (want $want), log=$(paste -sd'|' "$LOG") (want $want_log)"
    tail -n 25 "$work/out"
    failures=$((failures + 1))
  fi
}

vm='proxmox_virtual_environment_vm.node'
seed='proxmox_cloudinit_bootstrap'
echo CERT_KEY=test >"$work/env"

nodes
expect "all nodes healthy: do nothing" ok ""
nodes k8s-worker-2=2
expect "worker down for 2 minutes: keep waiting" ok ""
nodes k8s-worker-2=10
expect "broken worker: rebuild exactly that node" ok \
  "plan ${vm}[\"k8s-worker-2\"] $seed.worker[\"k8s-worker-2\"]|delete k8s-worker-2|apply"
expect "-e heal=false: only report" fail "" -e heal=false
HEAL_ENABLED=false expect "heal_enabled = false in terraform.tfvars: only report" fail ""
EXTRA_CHANGE="${vm}[\"k8s-cp-1\"]" expect "plan touches another node: stop before deleting anything" fail \
  "plan ${vm}[\"k8s-worker-2\"] $seed.worker[\"k8s-worker-2\"]"
nodes k8s-worker-2=missing
expect "worker missing from the cluster: rebuild" ok \
  "plan ${vm}[\"k8s-worker-2\"] $seed.worker[\"k8s-worker-2\"]|delete k8s-worker-2|apply"
nodes k8s-worker-1=10 k8s-worker-2=10
expect "two broken nodes: do not repair" fail ""
nodes k8s-worker-1=10 k8s-cp-2=1
expect "one broken node, one just went down: do not repair" fail ""
nodes k8s-cp-1=10
expect "broken control plane: remove from etcd, upload certificates, rebuild" ok \
  "plan ${vm}[\"k8s-cp-1\"] $seed.control_plane[\"k8s-cp-1\"]|etcd remove id1|upload-certs|delete k8s-cp-1|apply" \
  -e bootstrap_env="$work/env"
kill "$api_pid"; wait "$api_pid" 2>/dev/null || true
nodes k8s-worker-2=10
expect "no API server answers: do not repair" fail ""

((failures == 0)) && echo "All tests passed."
exit "$((failures > 0))"
