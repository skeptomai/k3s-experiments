#!/usr/bin/env bash
# Proves, on a SCRATCH OpenBao, the two properties the live in-cluster instance depends on (k3s-experiments#30, docs/openbao.md):
#   1. AUTO-UNSEAL: with the same Transit seal config as the live cluster (satellite https://192.168.89.2:8200, key k3s-cluster-unseal), an instance
#      unseals itself straight after init and again after its process is killed and restarted, with its data intact and no human step.
#   2. RECOVERY: under that seal, 3 of the 5 RECOVERY keys mint a working root token with NO prior token, when the listener sets
#      disable_unauthed_generate_root_endpoints = false (the OpenBao 2.6 break-glass path); 1 key alone does not complete it.
# Touches nothing live: a throwaway namespace (bao-scratch2, deleted on exit), raft on an emptyDir, and the EXISTING unseal token (Secret
# openbao-autounseal-token, copied into the scratch namespace) which can only encrypt/decrypt with that one Transit key. It needs no root access to
# the satellite and writes nothing there except the scratch instance's own encrypted master key. Run from omen with kubectl; takes about 2 minutes.
# First run 2026-11-28 (by hand): 10 of 10 PASS. Usage: scripts/openbao-autounseal-drill.sh
set -uo pipefail
NS=bao-scratch2; P=bao-au
cleanup() { kubectl delete ns "$NS" --wait=true --timeout=120s >/dev/null 2>&1; }
trap cleanup EXIT
kubectl delete ns "$NS" --wait=true --timeout=120s >/dev/null 2>&1
kubectl create ns "$NS" >/dev/null || exit 1
kubectl -n openbao get secret openbao-autounseal-token -o json | python3 -c '
import json, sys
d = json.load(sys.stdin)
print(json.dumps({"apiVersion": "v1", "kind": "Secret", "metadata": {"name": "unseal-token", "namespace": sys.argv[1]}, "data": {"token": d["data"]["token"]}}))' "$NS" | kubectl apply -f - >/dev/null || exit 1
kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: ConfigMap
metadata: {name: cfg, namespace: $NS}
data:
  b.hcl: |
    api_addr = "http://127.0.0.1:8200"
    cluster_addr = "http://127.0.0.1:8201"
    listener "tcp" {
      address = "127.0.0.1:8200"
      tls_disable = true
      disable_unauthed_generate_root_endpoints = false
    }
    storage "raft" {
      path = "/data"
      node_id = "scratch2"
    }
    seal "transit" {
      address         = "https://192.168.89.2:8200"
      key_name        = "k3s-cluster-unseal"
      mount_path      = "transit/"
      tls_skip_verify = "true"
    }
---
apiVersion: v1
kind: Pod
metadata: {name: $P, namespace: $NS}
spec:
  restartPolicy: Always
  securityContext: {runAsNonRoot: true, runAsUser: 100, runAsGroup: 1000, fsGroup: 1000}
  nodeSelector: {node-class: performance}
  containers:
    - name: bao
      image: quay.io/openbao/openbao:2.6.1
      command: ["bao"]
      args: ["server", "-config=/cfg/b.hcl"]
      env:
        - name: BAO_TOKEN
          valueFrom: {secretKeyRef: {name: unseal-token, key: token}}
      volumeMounts: [{name: cfg, mountPath: /cfg}, {name: data, mountPath: /data}]
  volumes:
    - {name: cfg, configMap: {name: cfg}}
    - {name: data, emptyDir: {}}
YAML
kubectl -n "$NS" wait --for=condition=Ready pod/"$P" --timeout=180s >/dev/null || { echo "scratch pod did not become ready"; exit 1; }

# The pod carries the Transit token as BAO_TOKEN, which these calls must not send: blank it (bx) or replace it (bt).
bx() { kubectl -n "$NS" exec -i "$P" -- env BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN= bao "$@"; }
bt() { local t=$1; shift; kubectl -n "$NS" exec -i "$P" -- env BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN="$t" bao "$@"; }
jf() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1" 2>/dev/null; }
st() { bx status -format=json 2>/dev/null | jf '"type=%s initialized=%s sealed=%s" % (d["type"], d["initialized"], d["sealed"])'; }
restarts() { kubectl -n "$NS" get pod "$P" -o jsonpath='{.status.containerStatuses[0].restartCount}'; }
pass=0; fail=0; ok() { echo "PASS  $1"; pass=$((pass+1)); }; bad() { echo "FAIL  $1"; fail=$((fail+1)); }

echo "before init:  $(st)"
INIT=$(bx operator init -recovery-shares=5 -recovery-threshold=3 -format=json)
ROOT=$(printf '%s' "$INIT" | jf 'd["root_token"]')
mapfile -t RK < <(printf '%s' "$INIT" | jf '"\n".join(d["recovery_keys_b64"])')
echo "after init:   $(st)   (recovery keys issued: ${#RK[@]})"
[ "${#RK[@]}" = 5 ] && ok "init under the Transit seal issued 5 recovery keys (not unseal keys)" || bad "recovery key count ${#RK[@]}"
st | grep -q "sealed=False" && ok "auto-unsealed straight after init, no unseal call made" || bad "not unsealed after init"

# Marker data, then kill the process; the emptyDir keeps the storage across a container restart.
bt "$ROOT" secrets enable -path=marker kv >/dev/null 2>&1; bt "$ROOT" kv put marker/proof value=survived-restart >/dev/null 2>&1
bt "$ROOT" kv get -field=value marker/proof 2>/dev/null | grep -q survived-restart && ok "marker secret written" || bad "marker write"
R0=$(restarts)
kubectl -n "$NS" exec "$P" -- sh -c 'kill 1' >/dev/null 2>&1
for _ in $(seq 1 40); do R=$(restarts); [ "$R" -gt "$R0" ] && break; sleep 3; done
for _ in $(seq 1 40); do [ "$(kubectl -n "$NS" get pod "$P" -o jsonpath='{.status.containerStatuses[0].ready}')" = true ] && st >/dev/null 2>&1 && break; sleep 3; done
sleep 3; echo "after restart ($R0 -> $R restarts): $(st)"
[ "$R" -gt "$R0" ] && ok "the container was restarted (restart count $R0 -> $R)" || bad "container did not restart"
st | grep -q "sealed=False" && ok "AUTO-UNSEAL: it came back unsealed by itself after the restart, no human step" || bad "sealed after restart"
bt "$ROOT" kv get -field=value marker/proof 2>/dev/null | grep -q survived-restart && ok "the data written before the restart is intact" || bad "data lost across restart"

# Recovery with no token: legacy generate-root endpoint (enabled by the listener option), 3 of 5 recovery keys.
START=$(bx write -force -format=json sys/generate-root/attempt 2>&1)
NONCE=$(printf '%s' "$START" | jf 'd["data"]["nonce"]'); OTP=$(printf '%s' "$START" | jf 'd["data"]["otp"]')
[ -n "$NONCE" ] && ok "generate-root started with NO token (legacy endpoint, listener option false)" || bad "generate-root did not start: $(echo "$START" | head -2)"
ENC=""
for k in 0 1 2; do
  U=$(bx write -format=json sys/generate-root/update key="${RK[$k]}" nonce="$NONCE" 2>&1)
  e=$(printf '%s' "$U" | jf 'd["data"].get("encoded_token","")'); [ -n "$e" ] && ENC=$e
  echo "  recovery key $((k+1)) accepted (complete=$(printf '%s' "$U" | jf 'd["data"].get("complete")'))"
done
[ -n "$ENC" ] && ok "3 of 5 RECOVERY keys completed the generation under the auto-unseal seal" || bad "generation did not complete with 3 recovery keys"
TOK=$(python3 - "$ENC" "$OTP" <<'PY'
import base64, sys
e, o = sys.argv[1:3]
print("".join(chr(x ^ y) for x, y in zip(base64.b64decode(e + "=" * (-len(e) % 4)), o.encode())))
PY
)
POL=$(bt "$TOK" token lookup -format=json 2>/dev/null | jf '",".join(d["data"]["policies"])')
[ "$POL" = root ] && ok "the minted token is a working root token (policies: $POL), with no prior token" || bad "minted token policies='$POL'"

# Control: one key alone must not complete a generation.
START2=$(bx write -force -format=json sys/generate-root/attempt 2>&1); N2=$(printf '%s' "$START2" | jf 'd["data"]["nonce"]')
bx write -format=json sys/generate-root/update key="${RK[3]}" nonce="$N2" 2>&1 | jf '"COMPLETE" if d["data"].get("complete") else "incomplete"' | grep -q incomplete \
  && ok "control: 1 recovery key alone does not complete a generation" || bad "control: one key completed"
echo; echo "== summary: $pass passed, $fail failed"; [ "$fail" -eq 0 ]
