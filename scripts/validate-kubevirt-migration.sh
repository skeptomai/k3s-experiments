#!/usr/bin/env bash
# Does a KubeVirt live migration work? Validation for pelagos#662 (pullable imageID: the migration TARGET pod pulls the image by the id the source
# pod reported, so an unpullable id breaks migration). Run from omen. Creates a throwaway cirros VMI in namespace lab-mig and removes it.
#   M1  the VMI reaches Running and KubeVirt marks it LiveMigratable
#   M2  the launcher pod's imageID is the pullable form (repo@sha256:...)
#   M3  a VirtualMachineInstanceMigration reaches phase Succeeded within 240 s
#   M4  the VMI is then on a different node than before, and the target pod had no image pull failure
set -uo pipefail
NS=lab-mig; PASS=0; FAIL=0
say() { echo "$*"; }
ok() { say "PASS  $1"; PASS=$((PASS+1)); }
bad() { say "FAIL  $1${2:+  ($2)}"; FAIL=$((FAIL+1)); }
jp() { kubectl -n $NS get "$@" 2>/dev/null; }
cleanup() { trap - EXIT; kubectl delete ns $NS --wait=true --timeout=200s >/dev/null 2>&1; say; say "== $PASS passed, $FAIL failed"; [ "$PASS" -gt 0 ] && [ "$FAIL" -eq 0 ]; exit $?; }
trap cleanup EXIT
kubectl get crd virtualmachineinstancemigrations.kubevirt.io >/dev/null 2>&1 || { say "FAIL KubeVirt migration CRD missing"; exit 1; }
kubectl create ns $NS >/dev/null 2>&1
kubectl -n $NS apply -f - >/dev/null <<'YAML'
apiVersion: kubevirt.io/v1
kind: VirtualMachineInstance
metadata: {name: mig}
spec:
  domain:
    cpu: {cores: 1}
    memory: {guest: 256Mi}
    devices:
      disks: [{name: containerdisk, disk: {bus: virtio}}]
      interfaces: [{name: default, masquerade: {}}]
  networks: [{name: default, pod: {}}]
  volumes: [{name: containerdisk, containerDisk: {image: "quay.io/kubevirt/cirros-container-disk-demo:v1.8.4"}}]
YAML
for _ in $(seq 1 60); do [ "$(jp vmi mig -o jsonpath='{.status.phase}')" = Running ] && break; sleep 4; done
[ "$(jp vmi mig -o jsonpath='{.status.phase}')" = Running ] || { bad "M1 VMI Running within 240 s" "phase=$(jp vmi mig -o jsonpath='{.status.phase}')"; exit 1; }
lm=$(jp vmi mig -o jsonpath='{.status.conditions[?(@.type=="LiveMigratable")].status}')
[ "$lm" = True ] && ok "M1 VMI Running and LiveMigratable" || { bad "M1 LiveMigratable" "condition='$lm' reason=$(jp vmi mig -o jsonpath='{.status.conditions[?(@.type=="LiveMigratable")].message}')"; exit 1; }
SRC=$(jp vmi mig -o jsonpath='{.status.nodeName}'); [ -n "$SRC" ] || { bad "source node unknown"; exit 1; }
iid=$(jp pods -l kubevirt.io=virt-launcher -o jsonpath='{.items[0].status.containerStatuses[?(@.name=="compute")].imageID}')
case "$iid" in *@sha256:*) ok "M2 the launcher pod's imageID is pullable: ${iid:0:70}";; *) bad "M2 imageID form" "'$iid'";; esac
say "     source node $SRC"
kubectl -n $NS apply -f - >/dev/null <<'YAML'
apiVersion: kubevirt.io/v1
kind: VirtualMachineInstanceMigration
metadata: {name: mig-1}
spec: {vmiName: mig}
YAML
for _ in $(seq 1 60); do ph=$(jp vmim mig-1 -o jsonpath='{.status.phase}'); [ "$ph" = Succeeded ] || [ "$ph" = Failed ] && break; sleep 4; done
ph=$(jp vmim mig-1 -o jsonpath='{.status.phase}')
[ "$ph" = Succeeded ] && ok "M3 the migration Succeeded" || bad "M3 migration phase" "phase='$ph' reason=$(jp vmim mig-1 -o jsonpath='{.status.migrationState.failureReason}')"
DST=$(jp vmi mig -o jsonpath='{.status.nodeName}')
[ -n "$DST" ] && [ "$DST" != "$SRC" ] && ok "M4 the VMI moved $SRC -> $DST" || bad "M4 node changed" "src=$SRC now='$DST'"
pulls=$(jp events -o json | python3 -c 'import json,sys
d=json.load(sys.stdin); print(sum(1 for e in d["items"] if e.get("reason") in ("Failed","ErrImagePull","ImagePullBackOff") and "pull" in (e.get("message","")+e.get("reason","")).lower()))')
[[ "$pulls" =~ ^[0-9]+$ ]] || { bad "M4 could not count pull failures"; pulls=x; }
[ "$pulls" = 0 ] && ok "M4 no image pull failure event in the namespace" || bad "M4 image pull failures" "$pulls event(s): $(jp events -o json | python3 -c 'import json,sys; [print(e["reason"],e["message"][:120]) for e in json.load(sys.stdin)["items"] if "pull" in (e.get("message","")+e.get("reason","")).lower()]' | head -3)"
