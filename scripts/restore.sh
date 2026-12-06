#!/usr/bin/env bash
# restore.sh — brings the platform back after `terraform apply` in environments/dev.
# The counterpart of cleanup.sh: installs what Terraform does NOT and Argo CD can't
# install for itself (LB controller, Argo CD, the Grafana Secret), then hands the
# rest to Argo via the root app. Safe to re-run: every step is idempotent.
set -euo pipefail

REGION="eu-central-1"
PROFILE="devops45"
CLUSTER="devops45-dev-eks"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

echo "==> [1/5] kubeconfig for $CLUSTER..."
aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" --profile "$PROFILE"
# Safety: never install into the wrong cluster (e.g. the local k3s).
case "$(kubectl config current-context)" in
  *"$CLUSTER"*) ;;
  *) echo "Wrong kubectl context: $(kubectl config current-context). Aborting."; exit 1 ;;
esac

echo "==> [2/5] Helm repos..."
helm repo add eks https://aws.github.io/eks-charts --force-update
helm repo add argo https://argoproj.github.io/argo-helm --force-update
helm repo update

echo "==> [3/5] AWS Load Balancer Controller (values from Terraform outputs)..."
cd "$REPO_ROOT/environments/dev"
LB_ROLE_ARN="$(terraform output -raw lb_controller_role_arn)"
VPC_ID="$(terraform output -raw vpc_id)"
# --wait: the controller registers admission webhooks for Services/Ingresses; applying
# the app before it is ready fails with "failed calling webhook ... no endpoints".
# keepTLSSecret: by default every upgrade generates a NEW webhook CA; until the pods
# reload it, every Service create fails with "x509: unknown authority". Reuse the
# existing cert so re-running this script is safe.
helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller -n kube-system \
  --version 3.5.0 --wait \
  --set clusterName="$CLUSTER" \
  --set serviceAccount.create=true \
  --set serviceAccount.name=aws-load-balancer-controller \
  --set "serviceAccount.annotations.eks\.amazonaws\.com/role-arn=$LB_ROLE_ARN" \
  --set region="$REGION" \
  --set vpcId="$VPC_ID" \
  --set keepTLSSecret=true

echo "==> [4/5] Grafana admin Secret (outside git; Argo installs the stack itself)..."
cd "$REPO_ROOT"
# Only if missing: re-running the script must not change the password.
kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
if ! kubectl get secret grafana-admin -n monitoring >/dev/null 2>&1; then
  kubectl create secret generic grafana-admin -n monitoring \
    --from-literal=admin-user=admin \
    --from-literal=admin-password="$(openssl rand -base64 24)"
fi

echo "==> [5/5] Argo CD + root app (app of apps: everything else comes from git)..."
helm upgrade --install argocd argo/argo-cd -n argocd --create-namespace \
  --version 10.20.4 -f k8s/argocd/argocd-values.yaml --wait
kubectl apply -f k8s/argocd/root.yaml
# First wait for root to create the child Applications: `wait --all` on zero
# objects fails with "no matching resources found".
kubectl wait application/root -n argocd \
  --for=jsonpath='{.status.sync.status}'=Synced --timeout=5m
kubectl wait applications --all -n argocd \
  --for=jsonpath='{.status.health.status}'=Healthy --timeout=15m

echo "==> Restore done. Check: kubectl get pods -A | grep -v Running"