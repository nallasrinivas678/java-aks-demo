#!/usr/bin/env bash
# Installs the cluster add-ons the app depends on, into the cluster that the
# current kubeconfig points at. Idempotent: safe to run on every deploy.
#
#   AWS Load Balancer Controller - turns the app's Ingress into an ALB
#   External Secrets Operator    - syncs the DB secret from Secrets Manager
#   metrics-server               - CPU metrics for the HorizontalPodAutoscaler
#
# Their IAM permissions come from EKS Pod Identity associations created by
# Terraform (infra/modules/region/pod_identity.tf), matched by namespace +
# ServiceAccount name, which is why those names are fixed here.
#
# Usage: install.sh <region> <cluster-name> <vpc-id>
set -euo pipefail

REGION="$1"
CLUSTER="$2"
VPC_ID="$3"

# Pinned chart versions: upgrade deliberately, never implicitly.
# Check for newer ones with: helm search repo <repo>/<chart> --versions
LBC_CHART_VERSION="${LBC_CHART_VERSION:-1.13.0}"
ESO_CHART_VERSION="${ESO_CHART_VERSION:-0.19.2}"
METRICS_SERVER_CHART_VERSION="${METRICS_SERVER_CHART_VERSION:-3.13.0}"

helm repo add eks https://aws.github.io/eks-charts --force-update
helm repo add external-secrets https://charts.external-secrets.io --force-update
helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/ --force-update
helm repo update

helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
  --namespace kube-system \
  --version "$LBC_CHART_VERSION" \
  --set clusterName="$CLUSTER" \
  --set region="$REGION" \
  --set vpcId="$VPC_ID" \
  --set serviceAccount.create=true \
  --set serviceAccount.name=aws-load-balancer-controller \
  --wait --timeout 5m

helm upgrade --install external-secrets external-secrets/external-secrets \
  --namespace external-secrets --create-namespace \
  --version "$ESO_CHART_VERSION" \
  --set installCRDs=true \
  --set serviceAccount.name=external-secrets \
  --wait --timeout 5m

helm upgrade --install metrics-server metrics-server/metrics-server \
  --namespace kube-system \
  --version "$METRICS_SERVER_CHART_VERSION" \
  --wait --timeout 5m
