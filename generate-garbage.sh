#!/bin/bash
# =============================================================
# generate-garbage.sh — Generates "garbage" resources in OSCAR
# to test that cleanup policies are working.
#
# Generates garbage in the real services namespace (oscar-svc) and other
# additional test namespaces, to be able to test
# oscar-janitor.sh --all-user-namespaces.
#
# Usage:
#   ./generate-garbage.sh           # generates everything, in all namespaces
#   ./generate-garbage.sh jobs      # only Jobs
#   ./generate-garbage.sh pvcs      # only PVCs
#   ./generate-garbage.sh configmaps # only orphaned ConfigMaps
#   ./generate-garbage.sh deploy    # only orphaned Deployment/Service (+ discovery label)
#   ./generate-garbage.sh images    # only images
#   ./generate-garbage.sh clean     # deletes the generated resources (namespaces are kept)
#   ./generate-garbage.sh clean-ns  # deletes resources AND removes the test namespaces
# =============================================================
NS_BASE="oscar-svc"
# Additional test namespaces, to simulate a multi-tenant OSCAR deployment
# and be able to test --all-user-namespaces. Edit this list if you
# want more/less namespaces or different names.
EXTRA_NAMESPACES=("oscar-svc-team-a" "oscar-svc-team-b")
NAMESPACES=("$NS_BASE" "${EXTRA_NAMESPACES[@]}")

LABEL="oscar-cleanup-test=true"
TARGET="${1:-all}"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
ok()   { echo -e "${GREEN}  ✓ $1${NC}"; }
info() { echo -e "  · $1"; }
sep()  { echo ""; echo "━━━ $1 ━━━"; }

ensure_namespace() {
  local ns="$1"
  if kubectl get ns "$ns" >/dev/null 2>&1; then
    info "Namespace '$ns' ya existe"
  else
    kubectl create ns "$ns" >/dev/null 2>&1 && ok "Namespace '$ns' creado"
  fi
}

# ── LIMPIEZA de lo generado ───────────────────────────────────
if [ "$TARGET" == "clean" ] || [ "$TARGET" == "clean-ns" ]; then
  echo "Borrando recursos de prueba en: ${NAMESPACES[*]}..."
  for ns in "${NAMESPACES[@]}"; do
    kubectl get ns "$ns" >/dev/null 2>&1 || continue
    kubectl delete jobs,pods,pvc,configmap,deployment,service -n "$ns" -l $LABEL 2>/dev/null \
      && ok "Resources deleted in $ns" || true
  done
  docker exec oscar-control-plane \
    crictl rmi busybox:1.35 busybox:1.36 alpine:3.17 2>/dev/null \
    && ok "Test images deleted" || true
  if [ "$TARGET" == "clean-ns" ]; then
    for ns in "${EXTRA_NAMESPACES[@]}"; do
      kubectl delete ns "$ns" 2>/dev/null && ok "Test namespace '$ns' deleted" || true
    done
  fi
  echo ""
  echo "Cleanup of test resources completed."
  exit 0
fi

echo ""
echo "┌────────────────────────────────────────────┐"
echo "│  OSCAR — Garbage Generator for Testing  │"
echo "└────────────────────────────────────────────┘"
echo ""
echo "Target Namespaces: ${NAMESPACES[*]}"

# The test namespaces must exist before generating anything in them
# (oscar-svc is assumed to already exist, but ensure_namespace won't fail if it does)
for ns in "${NAMESPACES[@]}"; do
  ensure_namespace "$ns"
done

# ── 1. JOBS ───────────────────────────────────────────────────
if [ "$TARGET" == "all" ] || [ "$TARGET" == "jobs" ]; then
sep "1. Jobs completados y fallidos"
for ns in "${NAMESPACES[@]}"; do
info "Namespace: $ns"
# Job that completes correctly
kubectl apply -f - <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: garbage-job-completed-1
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  template:
    metadata:
      labels:
        oscar-cleanup-test: "true"
    spec:
      restartPolicy: Never
      containers:
        - name: worker
          image: busybox:latest
          command: ["sh", "-c", "echo 'Job completado OK'; sleep 2"]
EOF
ok "Job completed #1 created ($ns)"
kubectl apply -f - <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: garbage-job-completed-2
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  template:
    metadata:
      labels:
        oscar-cleanup-test: "true"
    spec:
      restartPolicy: Never
      containers:
        - name: worker
          image: busybox:latest
          command: ["sh", "-c", "echo 'Otro job completado'; sleep 1"]
EOF
ok "Job completed #2 created ($ns)"
# Job that fails
kubectl apply -f - <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: garbage-job-failed-1
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  backoffLimit: 0
  template:
    metadata:
      labels:
        oscar-cleanup-test: "true"
    spec:
      restartPolicy: Never
      containers:
        - name: worker
          image: busybox:latest
          command: ["sh", "-c", "echo 'Este job va a fallar'; exit 1"]
EOF
ok "Job failed #1 created ($ns)"
done
info "Waiting for jobs to complete (15s)..."
sleep 15
for ns in "${NAMESPACES[@]}"; do
  echo "  -- $ns --"
  kubectl get jobs -n "$ns" -l $LABEL
done
fi

# ── 2. PVCs ───────────────────────────────────────────────────
if [ "$TARGET" == "all" ] || [ "$TARGET" == "pvcs" ]; then
sep "2. PVCs sin pod asociado"
for ns in "${NAMESPACES[@]}"; do
info "Namespace: $ns"
# PVC in Pending state (StorageClass doesn't exist — never bound)
kubectl apply -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: garbage-pvc-pending-1
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: nonexistent-storageclass
  resources:
    requests:
      storage: 1Gi
EOF
ok "PVC Pending #1 created ($ns, StorageClass doesn't exist)"
kubectl apply -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: garbage-pvc-pending-2
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
    oscar.upv.es/transient: "true"
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: nonexistent-storageclass
  resources:
    requests:
      storage: 512Mi
EOF
ok "PVC Pending #2 created ($ns, marked as transient)"
# PVC created and mounted by a Job that has already completed (will remain orphaned)
kubectl apply -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: garbage-pvc-orphan-1
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: nfs
  resources:
    requests:
      storage: 100Mi
EOF
ok "Orphaned PVC #1 created ($ns, mounted by Job that has already completed)"
kubectl apply -f - <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: garbage-job-with-pvc
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  template:
    metadata:
      labels:
        oscar-cleanup-test: "true"
    spec:
      restartPolicy: Never
      containers:
        - name: writer
          image: busybox:latest
          command: ["sh", "-c", "echo 'writing to PVC'; sleep 3; echo 'done'"]
          volumeMounts:
            - name: data
              mountPath: /data
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: garbage-pvc-orphan-1
EOF
ok "Job with PVC created ($ns, the PVC will remain orphaned when the Job completes)"
done
for ns in "${NAMESPACES[@]}"; do
  echo "  -- $ns --"
  kubectl get pvc -n "$ns" -l $LABEL
done
fi

# ── 3. ORPHANED CONFIGMAPS ───────────────────────────────────
if [ "$TARGET" == "all" ] || [ "$TARGET" == "configmaps" ]; then
sep "3. Orphaned ConfigMaps"
for ns in "${NAMESPACES[@]}"; do
info "Namespace: $ns"
for i in 1 2 3; do
kubectl apply -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: garbage-configmap-$i
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
data:
  funcion: "oscar-funcion-eliminada-$i"
  fecha: "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  estado: "huerfano"
EOF
ok "Orphaned ConfigMap #$i created ($ns)"
done
done
for ns in "${NAMESPACES[@]}"; do
  echo "  -- $ns --"
  kubectl get configmap -n "$ns" -l $LABEL
done
fi

# ── 4. ORPHANED DEPLOYMENT/SERVICE (+ discovery label) ────
if [ "$TARGET" == "all" ] || [ "$TARGET" == "deploy" ]; then
sep "4. Orphaned Deployment/Service"
info "This section also adds the label 'serving.knative.dev/service' (the"
info "label used by oscar-janitor.sh --all-user-namespaces to discover namespaces)"
for ns in "${NAMESPACES[@]}"; do
info "Namespace: $ns"
# Deployment resembling a Knative "sync invocation" but WITHOUT an associated
# Service ConfigMap -> it should appear as an orphan in the deploy_svc check,
# and it enables --all-user-namespaces to discover this namespace.
kubectl apply -f - <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: garbage-deploy-orphan-1
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
    serving.knative.dev/service: garbage-deploy-orphan-1
spec:
  replicas: 0
  selector:
    matchLabels:
      app: garbage-deploy-orphan-1
  template:
    metadata:
      labels:
        app: garbage-deploy-orphan-1
        oscar-cleanup-test: "true"
    spec:
      containers:
        - name: worker
          image: busybox:latest
          command: ["sh", "-c", "sleep 3600"]
EOF
ok "Orphaned Deployment created ($ns, without associated Service ConfigMap)"
# Service without associated Deployment/endpoints
kubectl apply -f - <<EOF
apiVersion: v1
kind: Service
metadata:
  name: garbage-svc-orphan-1
  namespace: $ns
  labels:
    oscar-cleanup-test: "true"
spec:
  selector:
    app: no-existe-ningun-pod-con-esta-label
  ports:
    - port: 80
      targetPort: 8080
EOF
ok "Orphaned Service created ($ns, without endpoints)"
done
for ns in "${NAMESPACES[@]}"; do
  echo "  -- $ns --"
  kubectl get deploy,svc -n "$ns" -l $LABEL
done
fi

# ── 5. CONTAINER IMAGES ───────────────────────────────
if [ "$TARGET" == "all" ] || [ "$TARGET" == "images" ]; then
sep "5. Container images downloaded without active containers"
NODE="oscar-control-plane"
if docker ps --format '{{.Names}}' | grep -q "^${NODE}$"; then
  info "Downloading test images on the node (this may take a while)..."
  docker exec "$NODE" crictl pull busybox:1.35 2>/dev/null \
    && ok "Image busybox:1.35 downloaded" || true
  docker exec "$NODE" crictl pull busybox:1.36 2>/dev/null \
    && ok "Image busybox:1.36 downloaded" || true
  docker exec "$NODE" crictl pull alpine:3.17 2>/dev/null \
    && ok "Image alpine:3.17 downloaded" || true
  info "Current images on the node:"
  docker exec "$NODE" crictl images
else
  echo "Container '$NODE' not found — skipping images."
fi
fi

# ── Resumen ───────────────────────────────────────────────────
echo ""
echo "┌────────────────────────────────────────────────────────┐"
echo "│  Garbage generated in: ${NAMESPACES[*]}"
echo "│                                                        │"
echo "│  Now run, for example:                                 │"
echo "│                                                        │"
echo "│    ./oscar-janitor.sh --all-user-namespaces            │"
echo "│    ./generate-garbage.sh clean    # clean resources    │"
echo "│    ./generate-garbage.sh clean-ns # clean + namespaces│"
echo "└────────────────────────────────────────────────────────┘"
echo ""
