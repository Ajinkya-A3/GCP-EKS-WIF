# EKS → GCP Vertex AI — Keyless Auth via Workload Identity Federation

Access **Google Cloud Vertex AI** (and Cloud TTS / STT) from **AWS EKS** pods without any long-lived service account keys. Uses GCP Workload Identity Federation (WIF) + AWS IRSA for a fully keyless, production-grade setup.

---

## Architecture

```
┌──────────────────────────────────────────────────────────────────┐
│  AWS (EKS)                                                       │
│                                                                  │
│   Pod                                                            │
│    │  ① K8s ServiceAccount annotated with IAM Role ARN (IRSA)    │
│    │  ② EKS injects short-lived AWS credentials into pod         │
│    │                                                             │
│    ▼                                                             │
│   AWS IAM Role (eks-vertex-ai-role)                              │
│    │  Trust policy: only this namespace/SA can assume it         │
│    │  Permission: sts:GetCallerIdentity only                     │
└────┼─────────────────────────────────────────────────────────────┘
     │
     │  ③ Google Auth library builds a signed STS request
     │     and sends it to GCP Security Token Service
     ▼
┌──────────────────────────────────────────────────────────────────┐
│  GCP                                                             │
│                                                                  │
│   Workload Identity Pool (aws-eks-pool)                          │
│    └── AWS Provider (aws-provider)                               │
│         │  ④ Calls AWS STS to verify the signed request          │
│         │  ⑤ Checks account == your AWS account ID               │
│         │  ⑥ Runs CEL attribute_condition                        │
│         │  ⑦ Maps assertion.arn → google.subject                 │
│         │                                                        │
│         ▼                                                        │
│   GCP Short-lived Federated Token                                │
│         │                                                        │
│         ▼  ⑧ Impersonation (roles/iam.workloadIdentityUser)      │
│   GCP Service Account (vertex-ai-sa)                             │
│         │  roles/aiplatform.user                                 │
│         │  roles/cloudtextospeech.user                           │
│         │  roles/speech.client                                   │
│         │                                                        │
│         ▼  ⑨ Final SA access token (1hr lifetime)                │
│   Vertex AI / Cloud TTS / Cloud STT APIs                         │
└──────────────────────────────────────────────────────────────────┘
```

**No service account key files. No credential rotation. No secrets in CI/CD.**

---

## Repository Structure

```
eks-vertex-ai-wif/
├── aws/
│   ├── main.tf          # OIDC provider + IAM role + policy (IRSA)
│   ├── variables.tf
│   └── outputs.tf
├── gcp/
│   ├── main.tf          # WIF pool + AWS provider + GCP SA + IAM bindings
│   ├── variables.tf
│   └── outputs.tf
├── k8s/
│   └── manifests.yaml   # Namespace, ServiceAccount, Deployment
├── scripts/
│   ├── deploy.sh        # End-to-end deploy script
│   └── destroy.sh       # Teardown script
├── examples/
│   └── vertex_ai_voice.py  # Python usage example
└── terraform.tfvars     # Your values go here
```

---

## Prerequisites

| Tool        | Minimum Version | Install |
|-------------|----------------|---------|
| Terraform   | 1.5.0          | https://developer.hashicorp.com/terraform/install |
| AWS CLI     | 2.x            | https://docs.aws.amazon.com/cli/latest/userguide/install-cliv2.html |
| gcloud CLI  | latest         | https://cloud.google.com/sdk/docs/install |
| kubectl     | matches cluster | https://kubernetes.io/docs/tasks/tools/ |

**AWS auth:** `aws configure` or assume a role with permissions to create IAM resources and read EKS.

**GCP auth:** `gcloud auth application-default login` with a user/SA that has `roles/editor` or the specific roles listed in the IAM Roles section.

**EKS cluster:** Must already exist with OIDC enabled. Verify with:
```bash
aws eks describe-cluster --name YOUR_CLUSTER --query "cluster.identity.oidc"
```

---

## Quick Start

### 1. Edit `terraform.tfvars`

```hcl
# AWS
aws_region       = "ap-south-1"
aws_account_id   = "123456789012"    ← your 12-digit AWS account
eks_cluster_name = "my-eks-cluster"
eks_namespace    = "voice-app"
eks_sa_name      = "vertex-ai-sa"

# GCP
gcp_project_id     = "my-gcp-project"  ← GCP project ID string
gcp_project_number = "987654321098"    ← numeric project number
gcp_region         = "us-central1"
```

> **Find your GCP project number:**
> ```bash
> gcloud projects describe YOUR_PROJECT_ID --format="value(projectNumber)"
> ```

### 2. Run the deploy script

```bash
chmod +x scripts/deploy.sh scripts/destroy.sh
./scripts/deploy.sh
```

Or follow the manual steps below.

---

## Manual Step-by-Step

### Step 1 — Apply AWS Terraform

```bash
cd aws/
terraform init
terraform apply -var-file="../terraform.tfvars"

# Save the output
export EKS_ROLE_ARN=$(terraform output -raw eks_pod_iam_role_arn)
echo "IAM Role ARN: $EKS_ROLE_ARN"
cd ..
```

**What this creates:**
- AWS IAM OIDC Identity Provider for your EKS cluster
- IAM Role `eks-vertex-ai-role` with a trust policy locked to your K8s ServiceAccount
- IAM Policy allowing only `sts:GetCallerIdentity`

---

### Step 2 — Apply GCP Terraform

```bash
cd gcp/
terraform init
terraform apply \
  -var-file="../terraform.tfvars" \
  -var="eks_pod_iam_role_arn=$EKS_ROLE_ARN"

# Save outputs
export GCP_SA_EMAIL=$(terraform output -raw gcp_service_account_email)
export WIF_PROVIDER=$(terraform output -raw workload_identity_provider_name)
cd ..
```

**What this creates:**
- Enables required GCP APIs (iam, sts, iamcredentials, aiplatform, tts, stt)
- Workload Identity Pool `aws-eks-pool`
- AWS Provider `aws-provider` (trusts your AWS account, maps assertion fields)
- GCP Service Account `vertex-ai-sa` with Vertex AI + voice API roles
- IAM binding: your AWS IAM role → GCP SA (via `roles/iam.workloadIdentityUser`)

---

### Step 3 — Generate Credential Config

```bash
gcloud iam workload-identity-pools create-cred-config \
  "$WIF_PROVIDER" \
  --service-account="$GCP_SA_EMAIL" \
  --aws \
  --output-file=gcp-credential-config.json

cat gcp-credential-config.json  # inspect the generated file
```

This JSON tells the Google Auth library:
- Which WIF provider to exchange tokens with
- Which GCP SA to impersonate
- That the subject token type is AWS (not OIDC)

---

### Step 4 — Apply Kubernetes Resources

```bash
kubectl apply -f k8s/manifests.yaml

# Annotate the ServiceAccount with the IRSA role ARN
kubectl annotate serviceaccount vertex-ai-sa \
  --namespace voice-app \
  "eks.amazonaws.com/role-arn=$EKS_ROLE_ARN" \
  --overwrite

# Store the credential config as a K8s secret
kubectl create secret generic gcp-credentials \
  --from-file=credential-config.json=gcp-credential-config.json \
  --namespace voice-app \
  --dry-run=client -o yaml | kubectl apply -f -
```

---

### Step 5 — Update Your Deployment

In `k8s/manifests.yaml`, update the container image:
```yaml
image: your-ecr-repo/voice-app:latest
```

Then apply and verify:
```bash
kubectl rollout restart deployment/voice-app -n voice-app
kubectl rollout status deployment/voice-app -n voice-app
kubectl logs -l app=voice-app -n voice-app --tail=50
```

---

## How the AWS Provider Works in GCP WIF

When the pod calls a Vertex AI API, here is the exact token exchange flow:

```
1. EKS injects AWS creds into pod via IRSA
   └── AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_SESSION_TOKEN
       These are credentials for the IRSA role (not the node role)

2. Google Auth library signs an STS GetCallerIdentity request
   └── Uses the injected AWS creds to sign an HTTP request to:
         https://sts.amazonaws.com/?Action=GetCallerIdentity&Version=2011-06-15
       Does NOT call AWS yet — just creates a signed request payload

3. Sends the signed request to GCP Security Token Service
   POST https://sts.googleapis.com/v1/token
   Body:
     grant_type:         urn:ietf:params:oauth:grant-type:token-exchange
     audience:           //iam.googleapis.com/projects/.../providers/aws-provider
     subject_token:      <base64 of signed AWS STS request + headers>
     subject_token_type: urn:ietf:params:aws:token-type:aws4_request

4. GCP STS calls AWS STS using the signed request
   └── AWS returns: { Account, Arn, UserId }
       e.g. Arn = "arn:aws:sts::123456789012:assumed-role/eks-vertex-ai-role/session"

5. GCP validates the response
   └── Checks account matches aws.account_id in the provider config
   └── Evaluates attribute_condition CEL expression
   └── Maps assertion fields via attribute_mapping

6. GCP issues a short-lived federated token
   └── Token represents the WIF principal (not the GCP SA yet)
   └── Subject = the mapped assertion.arn value

7. Google Auth library calls iamcredentials.generateAccessToken()
   POST https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/vertex-ai-sa@.../token
   Authorization: Bearer <federated token from step 6>

8. GCP checks the IAM binding
   └── Is this WIF principal bound to the SA with workloadIdentityUser? → Yes
   └── Issues a final GCP SA access token (1 hour lifetime)

9. Pod calls Vertex AI / Cloud TTS / Cloud STT
   └── Uses the SA token — works exactly like a normal SA token
```

**All steps 1–9 are handled automatically by the Google Auth library.
Your application code just calls the GCP client library normally.**

---

## GCP IAM Roles Granted

| Role | Purpose |
|------|---------|
| `roles/aiplatform.user` | Vertex AI predictions, endpoints, model serving |
| `roles/cloudtextospeech.user` | Cloud Text-to-Speech synthesis |
| `roles/speech.client` | Cloud Speech-to-Text transcription |

To add more roles, add `google_project_iam_member` resources to `gcp/main.tf`.

---

## Security Notes

| Concern | How it's addressed |
|---------|-------------------|
| Long-lived keys | None used — all tokens are short-lived (1hr max) |
| Cross-account access | `attribute_condition` locks WIF to your AWS account only |
| Pod-level isolation | IRSA trust policy locks IAM role to one namespace + SA |
| Least privilege | Pod's AWS policy has only `sts:GetCallerIdentity` |
| Token rotation | Automatic — IRSA creds rotate every 15 min; GCP tokens expire in 1 hr |

**Making the `attribute_condition` stricter** (optional):
```hcl
# Lock to exactly one IAM role name (ignores session suffix)
attribute_condition = "assertion.arn.contains(\":assumed-role/eks-vertex-ai-role/\")"

# Lock to a specific role + session pattern
attribute_condition = "assertion.arn.startsWith(\"arn:aws:sts::${var.aws_account_id}:assumed-role/eks-vertex-ai-role/\")"
```

---

## Troubleshooting

### `Error: Could not load the default credentials`
- Check `GOOGLE_APPLICATION_CREDENTIALS` is set in the pod env
- Verify the secret is mounted at the right path
- Run `kubectl describe pod <pod-name> -n voice-app` to inspect mounts

### `Error 403: Permission denied on Vertex AI`
- Check GCP SA has `roles/aiplatform.user`
- Verify the `wif_binding` IAM member matches the exact IAM role ARN

### `Error: Unable to exchange token`
- Verify `aws_account_id` in GCP provider matches your actual AWS account
- Check the OIDC provider is registered: `aws iam list-open-id-connect-providers`
- Ensure `sts.googleapis.com` API is enabled

### `Error: The role defined in the ServiceAccount is not assumable`
- Check the K8s SA annotation matches the IAM role ARN exactly
- Verify the IRSA trust policy `sub` condition matches `system:serviceaccount:voice-app:vertex-ai-sa`

---

## Cleanup

```bash
./scripts/destroy.sh
```

Or manually:
```bash
kubectl delete -f k8s/manifests.yaml
cd gcp/ && terraform destroy -var-file="../terraform.tfvars" -var="eks_pod_iam_role_arn=dummy"
cd ../aws/ && terraform destroy -var-file="../terraform.tfvars"
```

---

## References

- [GCP Workload Identity Federation docs](https://cloud.google.com/iam/docs/workload-identity-federation)
- [AWS IRSA docs](https://docs.aws.amazon.com/eks/latest/userguide/iam-roles-for-service-accounts.html)
- [GCP WIF with AWS](https://cloud.google.com/iam/docs/workload-identity-federation-with-other-clouds)
- [google-auth Python library](https://google-auth.readthedocs.io/en/master/)
