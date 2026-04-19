#!/usr/bin/env bash
# ============================================================
# scripts/destroy.sh
# Tears down all resources in reverse order
# ============================================================
set -euo pipefail

echo "WARNING: This will destroy all WIF resources in AWS and GCP."
read -p "Are you sure? Type 'yes' to continue: " confirm
[ "$confirm" = "yes" ] || { echo "Aborted."; exit 0; }

# Remove K8s resources first
kubectl delete -f k8s/manifests.yaml --ignore-not-found=true
kubectl delete secret gcp-credentials -n voice-app --ignore-not-found=true

# Destroy GCP (must go before AWS — GCP references the AWS role ARN)
cd gcp/
EKS_ROLE_ARN=$(cd ../aws && terraform output -raw eks_pod_iam_role_arn 2>/dev/null || echo "unknown")
terraform destroy \
  -var-file="../terraform.tfvars" \
  -var="eks_pod_iam_role_arn=${EKS_ROLE_ARN}" \
  -auto-approve
cd ..

# Destroy AWS
cd aws/
terraform destroy -var-file="../terraform.tfvars" -auto-approve
cd ..

echo "All resources destroyed."
