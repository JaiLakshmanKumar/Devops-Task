#!/usr/bin/env bash
# One-command, idempotent setup: kind cluster + ingress-nginx + image + chart.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

CLUSTER=demo
NAMESPACE=demo
RELEASE=demo
IMAGE_REPO=demo-service
INGRESS_NGINX_VERSION=controller-v1.12.1   # pinned; ingress-nginx is EOL, see README

log() { printf '\n==> %s\n' "$*"; }

for bin in docker kind kubectl helm; do
  command -v "$bin" >/dev/null 2>&1 || { echo "missing required tool: $bin" >&2; exit 1; }
done

# 1. kind cluster (create or reuse)
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  log "kind cluster '$CLUSTER' already exists, reusing"
else
  log "creating kind cluster '$CLUSTER'"
  cat <<KINDCFG | kind create cluster --name "$CLUSTER" --config=-
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    kubeadmConfigPatches:
      - |
        kind: InitConfiguration
        nodeRegistration:
          kubeletExtraArgs:
            node-labels: "ingress-ready=true"
    extraPortMappings:
      - containerPort: 80
        hostPort: 80
        protocol: TCP
      - containerPort: 443
        hostPort: 443
        protocol: TCP
KINDCFG
fi
kubectl config use-context "kind-$CLUSTER" >/dev/null

# 2. ingress-nginx (kubectl apply is idempotent)
log "installing ingress-nginx ($INGRESS_NGINX_VERSION)"
kubectl apply -f "https://raw.githubusercontent.com/kubernetes/ingress-nginx/${INGRESS_NGINX_VERSION}/deploy/static/provider/kind/deploy.yaml"
log "waiting for ingress-nginx controller"
kubectl -n ingress-nginx rollout status deploy/ingress-nginx-controller --timeout=240s
kubectl -n ingress-nginx wait --for=condition=ready pod \
  --selector=app.kubernetes.io/component=controller --timeout=240s

# 3. build + load image. Tag = hash of service/ contents so code changes roll pods.
TAG="$(find service -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum | cut -c1-12)"
log "building ${IMAGE_REPO}:${TAG}"
docker build -t "${IMAGE_REPO}:${TAG}" service/
kind load docker-image "${IMAGE_REPO}:${TAG}" --name "$CLUSTER"

# 4. helm install/upgrade. Retry: the ingress admission webhook can lag the controller being Ready.
log "installing chart as release '$RELEASE' in namespace '$NAMESPACE'"
for attempt in 1 2 3 4 5; do
  if helm upgrade --install "$RELEASE" chart \
       --namespace "$NAMESPACE" --create-namespace \
       --set image.repository="$IMAGE_REPO" --set image.tag="$TAG" \
       --wait --timeout 180s; then
    break
  fi
  [ "$attempt" -eq 5 ] && { echo "helm install failed after $attempt attempts" >&2; exit 1; }
  echo "helm failed (attempt $attempt), retrying in 10s..."; sleep 10
done

log "done. Verify with:  curl -s -H 'Host: demo.local' http://localhost/"
