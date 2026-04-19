output "eks_pod_iam_role_arn" {
  description = "IAM Role ARN assumed by EKS pods via IRSA — pass this to the GCP terraform as var.eks_pod_iam_role_arn"
  value       = aws_iam_role.eks_vertex_ai_role.arn
}

output "eks_pod_iam_role_name" {
  description = "IAM Role name (useful for attaching additional policies later)"
  value       = aws_iam_role.eks_vertex_ai_role.name
}

output "eks_oidc_provider_arn" {
  description = "OIDC provider ARN registered in AWS IAM for this EKS cluster"
  value       = aws_iam_openid_connect_provider.eks_oidc.arn
}

output "eks_oidc_issuer_url" {
  description = "OIDC issuer URL of the EKS cluster"
  value       = data.aws_eks_cluster.cluster.identity[0].oidc[0].issuer
}

output "annotate_k8s_sa_command" {
  description = "Run this after terraform apply to link the K8s ServiceAccount to the IAM Role"
  value       = <<-EOT
    kubectl annotate serviceaccount ${var.eks_sa_name} \
      --namespace ${var.eks_namespace} \
      eks.amazonaws.com/role-arn=${aws_iam_role.eks_vertex_ai_role.arn} \
      --overwrite
  EOT
}
