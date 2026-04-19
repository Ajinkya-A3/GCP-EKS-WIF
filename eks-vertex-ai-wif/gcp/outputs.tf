output "gcp_service_account_email" {
  description = "GCP SA email — referenced in the credential config JSON"
  value       = google_service_account.vertex_ai_sa.email
}

output "workload_identity_pool_name" {
  description = "Full WIF pool resource name"
  value       = google_iam_workload_identity_pool.aws_pool.name
}

output "workload_identity_provider_name" {
  description = "Full WIF provider resource name — used in gcloud create-cred-config"
  value       = google_iam_workload_identity_pool_provider.aws_provider.name
}

output "credential_config_command" {
  description = "Run this command after apply to generate the credential config JSON for your pods"
  value       = <<-EOT
    gcloud iam workload-identity-pools create-cred-config \
      ${google_iam_workload_identity_pool_provider.aws_provider.name} \
      --service-account=${google_service_account.vertex_ai_sa.email} \
      --aws \
      --output-file=gcp-credential-config.json
  EOT
}

output "k8s_secret_command" {
  description = "Store the credential config as a K8s secret for your pods"
  value       = "kubectl create secret generic gcp-credentials --from-file=credential-config.json=gcp-credential-config.json -n voice-app"
}
