terraform {
  required_version = ">= 1.5.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 5.0"
    }
  }
}

provider "google" {
  project = var.gcp_project_id
  region  = var.gcp_region
}

# -------------------------------------------------------
# 1. Enable required GCP APIs
#
#    iamcredentials  → generateAccessToken / impersonation
#    sts             → token exchange endpoint (WIF core)
#    aiplatform      → Vertex AI
#    texttospeech    → Cloud TTS voice synthesis
#    speech          → Cloud STT voice recognition
# -------------------------------------------------------
resource "google_project_service" "apis" {
  for_each = toset([
    "iam.googleapis.com",
    "iamcredentials.googleapis.com",
    "sts.googleapis.com",
    "aiplatform.googleapis.com",
    "texttospeech.googleapis.com",
    "speech.googleapis.com",
  ])

  service            = each.value
  disable_on_destroy = false
}

# -------------------------------------------------------
# 2. Workload Identity Pool
#
#    A pool is the top-level container that groups one or
#    more external identity providers (AWS, Azure, GitHub,
#    any OIDC/SAML IdP) that you want GCP to trust.
#
#    Analogy: The pool is like a "trusted zone" — you
#    declare which external world GCP should accept tokens
#    from. Each provider inside the pool represents one
#    specific external system (e.g. your AWS account).
#
#    Tokens exchanged through this pool inherit the pool's
#    trust boundaries — a pool can have many providers but
#    each provider adds an independent trust relationship.
# -------------------------------------------------------
resource "google_iam_workload_identity_pool" "aws_pool" {
  workload_identity_pool_id = var.wif_pool_id
  display_name              = "AWS EKS Pool"
  description               = "Federated identity pool: accepts tokens from AWS EKS pods for Vertex AI"
  disabled                  = false

  depends_on = [google_project_service.apis]
}

# -------------------------------------------------------
# 3. AWS Provider inside the Workload Identity Pool
#
#    The provider is the specific external IdP within the
#    pool. For AWS, this means: GCP will trust signed STS
#    GetCallerIdentity responses from this AWS account.
#
#    HOW THE AWS PROVIDER WORKS (step by step):
#
#    Step A — Pod calls AWS STS GetCallerIdentity
#      The pod (via the Google Auth library or gcloud)
#      builds a signed HTTP request to:
#        https://sts.amazonaws.com/?Action=GetCallerIdentity
#      This request is signed with the pod's AWS creds
#      (the IRSA role credentials injected by EKS).
#      The pod does NOT send this request to AWS yet —
#      it packages the signed request headers as a token.
#
#    Step B — Pod sends the signed request to GCP STS
#      POST https://sts.googleapis.com/v1/token
#      Body contains:
#        - grant_type: urn:ietf:params:oauth:grant-type:token-exchange
#        - audience:   the WIF provider resource name
#        - subject_token: the base64-encoded signed AWS STS request
#        - subject_token_type: urn:ietf:params:aws:token-type:aws4_request
#
#    Step C — GCP STS verifies the AWS token
#      GCP calls AWS STS on behalf of the pod using the
#      signed request payload. AWS STS returns the caller's
#      identity (account, ARN, userId). GCP checks:
#        1. The response came from a valid AWS STS endpoint
#        2. account == aws.account_id configured here
#        3. attribute_condition CEL expression is true
#
#    Step D — GCP maps AWS fields to its attribute namespace
#      Using attribute_mapping, GCP promotes AWS STS fields
#      into internal attributes:
#        assertion.arn    → google.subject / attribute.aws_role
#        assertion.account → attribute.aws_account
#        assertion.userid  → attribute.aws_userid
#
#    Step E — GCP issues a short-lived federated token
#      The pod receives a GCP access token scoped to the
#      WIF pool. This token itself has NO GCP permissions
#      yet — it just proves "I am this AWS principal."
#
#    Step F — Pod impersonates the GCP Service Account
#      The pod calls iamcredentials.generateAccessToken()
#      using the federated token. GCP checks the IAM
#      binding (step 6 below) — if the WIF principal is
#      bound to the SA with workloadIdentityUser, it issues
#      a final short-lived SA access token.
#
#    Step G — Pod calls Vertex AI with the SA token
#      This token has the same permissions as the GCP SA
#      (roles/aiplatform.user, etc.) and works like any
#      normal service account token. It expires in 1 hour.
#
#    All steps A-G are handled automatically by:
#      - google-auth Python library
#      - google-cloud-* client libraries
#      - GOOGLE_APPLICATION_CREDENTIALS env var pointing
#        to the credential config JSON
# -------------------------------------------------------
resource "google_iam_workload_identity_pool_provider" "aws_provider" {
  workload_identity_pool_id          = google_iam_workload_identity_pool.aws_pool.workload_identity_pool_id
  workload_identity_pool_provider_id = var.wif_provider_id
  display_name                       = "AWS EKS Provider"
  description                        = "Trusts AWS STS tokens from account ${var.aws_account_id}"
  disabled                           = false

  # ---- Attribute Mapping ----
  # Maps fields from the AWS STS GetCallerIdentity response
  # into GCP's internal attribute namespace.
  #
  # Left side  (google.* / attribute.*) = GCP attribute name
  # Right side (assertion.*)            = field from AWS STS response
  #
  # assertion.arn:
  #   Full ARN of the caller, e.g.:
  #   "arn:aws:sts::123456789012:assumed-role/eks-vertex-ai-role/session-name"
  #   Used as google.subject (the unique identity in GCP's eyes)
  #   and attribute.aws_role (used in the IAM member binding below)
  #
  # assertion.account:
  #   "123456789012" — the 12-digit AWS account number
  #   Used in attribute_condition to gate access to your account only
  #
  # assertion.userid:
  #   AWS unique principal ID, e.g. "AROA1234567890EXAMPLE:session-name"
  #   Useful for fine-grained audit logging in Cloud Audit Logs
  attribute_mapping = {
    "google.subject"        = "assertion.arn"
    "attribute.aws_account" = "assertion.account"
    "attribute.aws_role"    = "assertion.arn"
    "attribute.aws_userid"  = "assertion.userid"
  }

  # ---- Attribute Condition (Security Gate) ----
  # A CEL (Common Expression Language) expression evaluated
  # against EVERY incoming token exchange request.
  # The request is REJECTED if this evaluates to false.
  #
  # This is your primary security boundary:
  # Only tokens from YOUR AWS account are accepted.
  # A valid AWS token from any other account is denied.
  #
  # You can make this stricter, e.g. to lock to one specific role:
  #   "assertion.arn.startsWith(\"arn:aws:sts::${var.aws_account_id}:assumed-role/eks-vertex-ai-role/\")"
  attribute_condition = "assertion.account == \"${var.aws_account_id}\""

  # ---- AWS-specific configuration ----
  aws {
    # The AWS account ID GCP should accept tokens from.
    # GCP uses this during token verification: after calling
    # AWS STS, it checks that the returned account matches this value.
    # Acts as a coarse first filter before attribute_condition runs.
    account_id = var.aws_account_id
  }
}

# -------------------------------------------------------
# 4. GCP Service Account for Vertex AI
#    This is the GCP identity that pods ultimately
#    impersonate to call Vertex AI APIs
# -------------------------------------------------------
resource "google_service_account" "vertex_ai_sa" {
  account_id   = var.gcp_sa_name
  display_name = "Vertex AI SA — EKS WIF"
  description  = "Impersonated by EKS pods via AWS Workload Identity Federation. No key files used."

  depends_on = [google_project_service.apis]
}

# -------------------------------------------------------
# 5. Grant Vertex AI + Voice API permissions to the SA
# -------------------------------------------------------

# Core Vertex AI: predictions, model serving, pipelines
resource "google_project_iam_member" "vertex_ai_user" {
  project = var.gcp_project_id
  role    = "roles/aiplatform.user"
  member  = "serviceAccount:${google_service_account.vertex_ai_sa.email}"
}

# Cloud Text-to-Speech (voice synthesis)
resource "google_project_iam_member" "tts_user" {
  project = var.gcp_project_id
  role    = "roles/cloudtextospeech.user"
  member  = "serviceAccount:${google_service_account.vertex_ai_sa.email}"
}

# Cloud Speech-to-Text (voice recognition)
resource "google_project_iam_member" "stt_user" {
  project = var.gcp_project_id
  role    = "roles/speech.client"
  member  = "serviceAccount:${google_service_account.vertex_ai_sa.email}"
}

# -------------------------------------------------------
# 6. IAM Binding: WIF Principal → GCP Service Account
#
#    This is the bridge that connects the federated AWS
#    identity to the GCP SA's permissions.
#
#    The member uses "principalSet://" which matches a
#    SET of identities sharing an attribute value, rather
#    than a single identity. This handles role sessions
#    where the ARN suffix changes per pod invocation:
#
#    arn:aws:sts::123:assumed-role/eks-vertex-ai-role/pod-xyz-1
#    arn:aws:sts::123:assumed-role/eks-vertex-ai-role/pod-xyz-2
#                                                      ^^^^^^^^
#                                     This part changes each session
#
#    By matching on attribute.aws_role (which equals the
#    full ARN including the session suffix), we lock to
#    the exact role ARN. If you want to match all sessions
#    of a role regardless of session name, use:
#      attribute.aws_role/arn:aws:iam::ACCOUNT:role/ROLE_NAME
#    instead of the assumed-role ARN.
# -------------------------------------------------------
resource "google_service_account_iam_member" "wif_binding" {
  service_account_id = google_service_account.vertex_ai_sa.name
  role               = "roles/iam.workloadIdentityUser"

  member = "principalSet://iam.googleapis.com/projects/${var.gcp_project_number}/locations/global/workloadIdentityPools/${var.wif_pool_id}/attribute.aws_role/${var.eks_pod_iam_role_arn}"
}
