terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

# -------------------------------------------------------
# 1. Fetch existing EKS cluster details
#    We need the OIDC issuer URL to set up IRSA.
#    IRSA = IAM Roles for Service Accounts — it allows
#    a specific K8s ServiceAccount to assume an IAM Role.
# -------------------------------------------------------
data "aws_eks_cluster" "cluster" {
  name = var.eks_cluster_name
}

# Strip "https://" prefix — AWS IAM needs the bare hostname+path
locals {
  oidc_issuer = replace(
    data.aws_eks_cluster.cluster.identity[0].oidc[0].issuer,
    "https://",
    ""
  )
}

# -------------------------------------------------------
# 2. Fetch the TLS certificate thumbprint of the EKS
#    OIDC endpoint — required by AWS to register the
#    OIDC provider and validate tokens it signs
# -------------------------------------------------------
data "tls_certificate" "eks_oidc" {
  url = data.aws_eks_cluster.cluster.identity[0].oidc[0].issuer
}

# -------------------------------------------------------
# 3. Register EKS as an OIDC Identity Provider in AWS IAM
#
#    This tells AWS IAM: "Trust JWT tokens that are issued
#    by this EKS cluster's OIDC endpoint."
#
#    Without this, AWS would refuse to evaluate the
#    AssumeRoleWithWebIdentity call that IRSA makes.
# -------------------------------------------------------
resource "aws_iam_openid_connect_provider" "eks_oidc" {
  url             = data.aws_eks_cluster.cluster.identity[0].oidc[0].issuer
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = [data.tls_certificate.eks_oidc.certificates[0].sha1_fingerprint]

  tags = {
    Name        = "${var.eks_cluster_name}-oidc-provider"
    Purpose     = "IRSA for Vertex AI WIF"
    ManagedBy   = "terraform"
  }
}

# -------------------------------------------------------
# 4. Trust policy for the pod IAM Role (IRSA)
#
#    Conditions lock this role to ONLY the specific
#    Kubernetes ServiceAccount in the specific namespace.
#    Any other pod in the cluster CANNOT assume this role.
#
#    Condition breakdown:
#    - :sub  → "system:serviceaccount:<ns>:<sa>" — exactly
#              which K8s SA can assume this role
#    - :aud  → must be "sts.amazonaws.com" — the audience
#              the OIDC token was issued for
# -------------------------------------------------------
data "aws_iam_policy_document" "eks_pod_assume_role" {
  statement {
    sid     = "AllowEKSPodAssumeRole"
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.eks_oidc.arn]
    }

    # Lock to the exact K8s ServiceAccount
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_issuer}:sub"
      values   = ["system:serviceaccount:${var.eks_namespace}:${var.eks_sa_name}"]
    }

    # Lock the token audience to STS
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_issuer}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

# -------------------------------------------------------
# 5. IAM Role that EKS pods will assume via IRSA
#    This is what GCP WIF will see as the "AWS identity"
#    when the pod calls Vertex AI
# -------------------------------------------------------
resource "aws_iam_role" "eks_vertex_ai_role" {
  name               = "eks-vertex-ai-role"
  description        = "Assumed by EKS pods to federate into GCP for Vertex AI access"
  assume_role_policy = data.aws_iam_policy_document.eks_pod_assume_role.json

  tags = {
    Purpose     = "GCP Vertex AI Workload Identity Federation"
    EKSCluster  = var.eks_cluster_name
    Namespace   = var.eks_namespace
    ManagedBy   = "terraform"
  }
}

# -------------------------------------------------------
# 6. Minimal IAM Policy — sts:GetCallerIdentity only
#
#    When the pod initiates GCP WIF token exchange, it
#    sends a signed AWS STS GetCallerIdentity request to
#    GCP's Security Token Service. GCP calls AWS STS to
#    verify that request is genuine.
#
#    The pod does NOT need S3, EC2, or any other AWS
#    permission — only this one action so GCP can verify
#    its identity.
# -------------------------------------------------------
data "aws_iam_policy_document" "sts_caller_identity" {
  statement {
    sid       = "AllowGetCallerIdentityForGCPWIF"
    effect    = "Allow"
    actions   = ["sts:GetCallerIdentity"]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "sts_caller_identity_policy" {
  name        = "eks-vertex-ai-sts-caller-identity"
  description = "Minimal policy: allows GCP WIF to verify the AWS pod identity"
  policy      = data.aws_iam_policy_document.sts_caller_identity.json

  tags = {
    ManagedBy = "terraform"
  }
}

resource "aws_iam_role_policy_attachment" "attach_sts_policy" {
  role       = aws_iam_role.eks_vertex_ai_role.name
  policy_arn = aws_iam_policy.sts_caller_identity_policy.arn
}
