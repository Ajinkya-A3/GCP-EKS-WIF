variable "gcp_project_id" {
  description = "GCP project ID (string identifier, e.g. 'my-gcp-project')"
  type        = string
}

variable "gcp_project_number" {
  description = "GCP project number (numeric, e.g. '987654321098') — used in WIF principal URLs"
  type        = string
}

variable "gcp_region" {
  description = "GCP region for Vertex AI API calls"
  type        = string
  default     = "us-central1"
}

variable "aws_account_id" {
  description = "AWS account ID that the EKS cluster lives in — used to scope the WIF pool to your account only"
  type        = string
}

variable "eks_pod_iam_role_arn" {
  description = "The IAM Role ARN assigned to EKS pods via IRSA — output from the AWS terraform. Only this role can impersonate the GCP SA."
  type        = string
  # Example: "arn:aws:iam::123456789012:role/eks-vertex-ai-role"
}

variable "wif_pool_id" {
  description = "Unique ID for the Workload Identity Pool (lowercase, hyphens allowed)"
  type        = string
  default     = "aws-eks-pool"
}

variable "wif_provider_id" {
  description = "Unique ID for the AWS provider inside the WIF pool"
  type        = string
  default     = "aws-provider"
}

variable "gcp_sa_name" {
  description = "GCP Service Account name that the pod will impersonate to call Vertex AI"
  type        = string
  default     = "vertex-ai-sa"
}
