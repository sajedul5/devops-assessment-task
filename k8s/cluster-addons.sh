#!/usr/bin/env bash
# Installs the two cluster add-ons the manifests rely on (pinned chart versions):
#   * Traefik      - Ingress controller, exposed on NodePort 30080 -> localhost:8088
#   * metrics-server - CPU metrics for the HorizontalPodAutoscaler
set -euo pipefail

helm repo add traefik https://traefik.github.io/charts >/dev/null
helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/ >/dev/null
helm repo update >/dev/null

helm upgrade --install traefik traefik/traefik --version 43.0.0 \
  --namespace traefik --create-namespace \
  --set service.spec.type=NodePort \
  --set ports.web.nodePort=30080 \
  --set ports.websecure.expose.default=false \
  --set nodeSelector."kubernetes\.io/hostname"=devops-task-control-plane \
  --set "tolerations[0].key=node-role.kubernetes.io/control-plane" \
  --set "tolerations[0].effect=NoSchedule" \
  --wait

# kind kubelets use self-signed certs, hence --kubelet-insecure-tls (local only).
helm upgrade --install metrics-server metrics-server/metrics-server --version 3.14.0 \
  --namespace kube-system \
  --set "args={--kubelet-insecure-tls}" \
  --wait
