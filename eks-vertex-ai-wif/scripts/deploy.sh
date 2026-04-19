#!/usr/bin/env bash
# ============================================================
# scripts/deploy.sh
# Full end-to-end deployment script for EKS → GCP Vertex AI
# WIF setup. Run from the repo root.
# ============================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
info()    { echo -e "${BLUE}[INFO]${NC}  $1"; }
success() { echo -e "${GREEN}[OK]${NC}    $1"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $1"; }
error()   { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

# ---- Prerequisites check ----
check_tools() {
  info "Checking required tools..."
  for tool in terraform aws gcloud kubectl; do
    command -v "$tool" >/dev/null 2>&1 || error "'$tool' is not installed or not in PATH"
  done
  success "All required tools found"
}

# ---- Step 1: Apply AWS terraform ----
apply_aws() {
  info "Applying AWS terraform (OIDC provider + IAM role)..."
  cd aws/
  terraform init -upgrade
  terraform apply -var-file="../terraform.tfvars" -auto-approve
  export EKS_ROLE_ARN=$(terraform output -raw eks_pod_iam_role_arn)
  success "AWS terraform applied. IAM Role ARN: $EKS_ROLE_ARN"
  cd ..
}

# ---- Step 2: Apply GCP terraform ----
apply_gcp() {
  info "Applying GCP terraform (WIF pool + provider + SA + IAM bindings)..."
  cd gcp/
  terraform init -upgrade
  terraform apply \
    -var-file="../terraform.tfvars" \
    -var="eks_pod_iam_role_arn=${EKS_ROLE_ARN}" \
    -auto-approve

  export GCP_SA_EMAIL=$(terraform output -raw gcp_service_account_email)
  export WIF_PROVIDER=$(terraform output -raw workload_identity_provider_name)
  success "GCP terraform applied. GCP SA: $GCP_SA_EMAIL"
  cd ..
}

# ---- Step 3: Generate credential config ----
generate_cred_config() {
  info "Generating GCP credential config JSON..."
  gcloud iam workload-identity-pools create-cred-config \
    "$WIF_PROVIDER" \
    --service-account="$GCP_SA_EMAIL" \
    --aws \
    --output-file=gcp-credential-config.json
  success "Credential config written to gcp-credential-config.json"
}

# ---- Step 4: Create Kubernetes resources ----
apply_k8s() {
  local NAMESPACE="voice-app"
  local SA_NAME="vertex-ai-sa"

  info "Applying Kubernetes manifests..."
  kubectl apply -f k8s/manifests.yaml

  info "Annotating K8s ServiceAccount with IAM Role ARN..."
  kubectl annotate serviceaccount "$SA_NAME" \
    --namespace "$NAMESPACE" \
    "eks.amazonaws.com/role-arn=${EKS_ROLE_ARN}" \
    --overwrite

  info "Creating GCP credential config secret in Kubernetes..."
  kubectl create secret generic gcp-credentials \
    --from-file=credential-config.json=gcp-credential-config.json \
    --namespace "$NAMESPACE" \
    --dry-run=client -o yaml | kubectl apply -f -

  success "Kubernetes resources applied"
}

# ---- Main ----
echo ""
echo "=============================================="
echo "  EKS → GCP Vertex AI WIF Deployment Script  "
echo "=============================================="
echo ""

check_tools
apply_aws
apply_gcp
generate_cred_config
apply_k8s

echo ""
success "Deployment complete!"
echo ""
echo "  GCP SA Email : $GCP_SA_EMAIL"
echo "  IAM Role ARN : $EKS_ROLE_ARN"
echo "  WIF Provider : $WIF_PROVIDER"
echo ""
echo "  Next: Update your deployment image and run:"
echo "  kubectl rollout restart deployment/voice-app -n voice-app"
