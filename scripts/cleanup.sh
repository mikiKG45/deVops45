#!/usr/bin/env bash
# cleanup.sh — deletes resources terraform destroy CANNOT, so destroy can succeed.
# The AWS Load Balancer Controller creates ALBs, target groups and security groups
# OUTSIDE Terraform state; left behind, they block VPC deletion.

set -euo pipefail

REGION="eu-central-1"
PROFILE="devops45"

echo "==> [1/4] Stopping Argo CD sync, then deleting Ingresses (controller removes ALBs)..."
# Only touch the EKS cluster: never run deletes against the local k3s by mistake.
if kubectl cluster-info >/dev/null 2>&1 && [[ "$(kubectl config current-context)" == *devops45-dev-eks* ]]; then
  # Argo self-heal would re-create a deleted Ingress (and with it a new ALB, which
  # then blocks VPC deletion). Delete the Applications first. Ours have no
  # resources-finalizer, so their objects stay; Argo just stops managing them.
  if kubectl get crd applications.argoproj.io >/dev/null 2>&1; then
    # root first: while it lives, it re-creates any child Application we delete.
    kubectl delete application root -n argocd --ignore-not-found
    kubectl delete applications --all -n argocd
  fi
  kubectl delete ingress --all --all-namespaces --ignore-not-found=true
  echo "    waiting 30s for the controller to delete ALBs..."
  sleep 30
else
  echo "    EKS cluster not reachable (or wrong kubectl context), skipping kubectl step."
fi

echo "==> [2/4] Uninstalling the AWS Load Balancer Controller (Helm)..."
helm uninstall aws-load-balancer-controller -n kube-system 2>/dev/null || echo "    already gone."

# Find our VPC by its Name tag.
VPC_ID=$(aws ec2 describe-vpcs --region "$REGION" --profile "$PROFILE" \
  --filters "Name=tag:Name,Values=devops45-dev-vpc" \
  --query "Vpcs[0].VpcId" --output text 2>/dev/null || echo "None")

if [ "$VPC_ID" = "None" ] || [ -z "$VPC_ID" ]; then
  echo "==> VPC not found (already destroyed?). Nothing to clean."
  exit 0
fi
echo "==> Target VPC: $VPC_ID"

echo "==> [3/4] Force-deleting leftover load balancers + target groups in the VPC..."
for LB in $(aws elbv2 describe-load-balancers --region "$REGION" --profile "$PROFILE" \
  --query "LoadBalancers[?VpcId=='$VPC_ID'].LoadBalancerArn" --output text); do
  echo "    deleting LB $LB"
  aws elbv2 delete-load-balancer --load-balancer-arn "$LB" --region "$REGION" --profile "$PROFILE" || true
done
echo "    waiting 20s for load balancer ENIs to detach..."
sleep 20

# A target group can't be deleted while a load balancer (even one being deleted)
# still uses it, so delete them AFTER the wait, with retries like the SGs below.
for TG in $(aws elbv2 describe-target-groups --region "$REGION" --profile "$PROFILE" \
  --query "TargetGroups[?VpcId=='$VPC_ID'].TargetGroupArn" --output text); do
  for attempt in 1 2 3 4 5; do
    if aws elbv2 delete-target-group --target-group-arn "$TG" --region "$REGION" --profile "$PROFILE" 2>/dev/null; then
      echo "    deleted target group $TG"
      break
    fi
    echo "    target group still in use, retry $attempt/5 in 10s..."
    sleep 10
  done
done

echo "==> [4/4] Deleting leftover controller-managed security groups (k8s-*)..."
for SG in $(aws ec2 describe-security-groups --region "$REGION" --profile "$PROFILE" \
  --filters "Name=vpc-id,Values=$VPC_ID" \
  --query "SecurityGroups[?starts_with(GroupName, 'k8s-')].GroupId" --output text); do
  # retry a few times: SG deletion fails while ENIs are still detaching
  for attempt in 1 2 3 4 5; do
    if aws ec2 delete-security-group --group-id "$SG" --region "$REGION" --profile "$PROFILE" 2>/dev/null; then
      echo "    deleted SG $SG"
      break
    fi
    echo "    SG $SG still in use, retry $attempt/5 in 15s..."
    sleep 15
  done
done

echo "==> Cleanup done. Now run: terraform destroy"
