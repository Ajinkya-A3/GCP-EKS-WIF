variable "aws_region" {
  description = "AWS region where EKS is deployed"
  type        = string
}

variable "aws_account_id" {
  description = "AWS account ID (12-digit numeric string)"
  type        = string
}

variable "eks_cluster_name" {
  description = "Name of the EKS cluster"
  type        = string
}

variable "eks_namespace" {
  description = "Kubernetes namespace where the app runs"
  type        = string
  default     = "voice-app"
}

variable "eks_sa_name" {
  description = "Kubernetes ServiceAccount name that the pod uses"
  type        = string
  default     = "vertex-ai-sa"
}
