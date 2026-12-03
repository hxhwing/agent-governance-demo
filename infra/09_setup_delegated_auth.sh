#!/usr/bin/env bash
# ==============================================================================
# Configure Google Cloud Agent Identity Auth Manager (3-Legged OAuth Delegation)
# Creates a managed 3LO AuthProvider for end-user delegation (on-behalf-of user)
# and grants the orchestrator Agent's SPIFFE identity access to retrieve user tokens.
#
# Required in .env or shell environment:
#   DELEGATED_OAUTH_CLIENT_ID
#   DELEGATED_OAUTH_CLIENT_SECRET
# ==============================================================================
set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_config.sh"

AUTH_PROVIDER_ID="${DELEGATED_AUTH_PROVIDER_ID:-liveops-google-3lo-provider}"
CLIENT_ID="${DELEGATED_OAUTH_CLIENT_ID:-}"
CLIENT_SECRET="${DELEGATED_OAUTH_CLIENT_SECRET:-}"
DEFAULT_CONTINUE_URI="${DELEGATED_CONTINUE_URI:-http://127.0.0.1:8085/?delegation=complete}"

if [[ -z "${CLIENT_ID}" || -z "${CLIENT_SECRET}" ]]; then
  echo "ERROR: DELEGATED_OAUTH_CLIENT_ID and DELEGATED_OAUTH_CLIENT_SECRET must be set in .env or environment." >&2
  exit 1
fi

echo "=== 1. Enabling Agent Identity APIs in ${PROJECT_ID} ==="
gcloud services enable \
  agentidentity.googleapis.com \
  agentidentitycredentials.googleapis.com \
  --project="${PROJECT_ID}" \
  --quiet || true

TOKEN=$(gcloud auth print-access-token --quiet)
PROVIDER_NAME="projects/${PROJECT_ID}/locations/${LOCATION}/authProviders/${AUTH_PROVIDER_ID}"
BASE_URL="https://agentidentity.googleapis.com/v1beta"

WORKLOAD_IDS_JSON="[]"
if [[ -n "${ORCHESTRATOR_SPIFFE_ID:-}" ]]; then
  WORKLOAD_IDS_JSON="[\"${ORCHESTRATOR_SPIFFE_ID}\"]"
fi

TMP_BODY="$(mktemp)"
trap 'rm -f "${TMP_BODY}"' EXIT

cat <<EOF > "${TMP_BODY}"
{
  "description": "Google 3-Legged OAuth (3LO) AuthProvider for Game LiveOps end-user delegation (userinfo + high-value ticket approval)",
  "allowedScopes": [
    "openid",
    "email",
    "profile",
    "https://www.googleapis.com/auth/userinfo.email",
    "https://www.googleapis.com/auth/userinfo.profile"
  ],
  "workloadIds": ${WORKLOAD_IDS_JSON},
  "authProviderTypeParams": {
    "threeLeggedOauth": {
      "authorizationUrl": "https://accounts.google.com/o/oauth2/v2/auth",
      "tokenUrl": "https://oauth2.googleapis.com/token",
      "clientId": "${CLIENT_ID}",
      "clientSecret": "${CLIENT_SECRET}",
      "enablePkce": true,
      "defaultContinueUri": "${DEFAULT_CONTINUE_URI}"
    }
  }
}
EOF

echo "=== 2. Upserting 3LO AuthProvider: ${PROVIDER_NAME} ==="
EXISTING_CODE=$(curl -s -o /dev/null -w "%{http_code}" \
  -H "Authorization: Bearer ${TOKEN}" \
  -H "x-goog-user-project: ${PROJECT_ID}" \
  "${BASE_URL}/${PROVIDER_NAME}")

if [[ "${EXISTING_CODE}" == "200" ]]; then
  echo "AuthProvider already exists; updating via PATCH..."
  RESP=$(curl -s -X PATCH \
    -H "Authorization: Bearer ${TOKEN}" \
    -H "Content-Type: application/json" \
    -H "x-goog-user-project: ${PROJECT_ID}" \
    "${BASE_URL}/${PROVIDER_NAME}?updateMask=description,allowedScopes,workloadIds,authProviderTypeParams" \
    -d @"${TMP_BODY}")
else
  echo "Creating AuthProvider ${AUTH_PROVIDER_ID}..."
  RESP=$(curl -s -X POST \
    -H "Authorization: Bearer ${TOKEN}" \
    -H "Content-Type: application/json" \
    -H "x-goog-user-project: ${PROJECT_ID}" \
    "${BASE_URL}/projects/${PROJECT_ID}/locations/${LOCATION}/authProviders?authProviderId=${AUTH_PROVIDER_ID}" \
    -d @"${TMP_BODY}")
fi

echo "${RESP}" | python3 -m json.tool

# Wait briefly and fetch final resource to read the generated redirectUrl
sleep 4
FINAL_JSON=$(curl -s \
  -H "Authorization: Bearer ${TOKEN}" \
  -H "x-goog-user-project: ${PROJECT_ID}" \
  "${BASE_URL}/${PROVIDER_NAME}")

REDIRECT_URL=$(echo "${FINAL_JSON}" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('authProviderTypeParams',{}).get('threeLeggedOauth',{}).get('redirectUrl',''))" 2>/dev/null || true)

echo ""
echo "======================================================================"
echo " AuthProvider Resource : ${PROVIDER_NAME}"
echo " Authorized RedirectURI: ${REDIRECT_URL}"
echo "======================================================================"

upsert_env_var "DELEGATED_AUTH_PROVIDER_ID" "${AUTH_PROVIDER_ID}"
upsert_env_var "DELEGATED_AUTH_PROVIDER" "${PROVIDER_NAME}"

echo "=== 3. Granting Agent Identity User IAM Role to Orchestrator SPIFFE Identity ==="
if [[ -n "${ORCHESTRATOR_SPIFFE_ID:-}" ]]; then
  gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
    --member="${ORCHESTRATOR_SPIFFE_ID}" \
    --role="roles/agentidentity.user" \
    --condition=None \
    --quiet >/dev/null && echo "  Granted roles/agentidentity.user to ${ORCHESTRATOR_SPIFFE_ID}" || true
fi

if [[ -n "${ORG_ID:-}" && -n "${PROJECT_NUMBER:-}" ]]; then
  PRINCIPAL_SET="principalSet://agents.global.org-${ORG_ID}.system.id.goog/attribute.platformContainer/aiplatform/projects/${PROJECT_NUMBER}"
  gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
    --member="${PRINCIPAL_SET}" \
    --role="roles/agentidentity.user" \
    --condition=None \
    --quiet >/dev/null && echo "  Granted roles/agentidentity.user to ${PRINCIPAL_SET}" || true
fi

echo "=== 4. Registering Google Delegated Auth APIs Endpoint in Agent Registry ==="
TMP_EP="$(mktemp)"
python3 - <<PYEOF
import json
ep_payload = {
    "displayName": "Google Delegated Auth & OIDC APIs",
    "description": "Agent Identity Credentials Broker & Google OIDC UserInfo APIs for 3LO end-user delegation",
    "endpointSpec": {"type": "NO_SPEC"},
    "interfaces": [
        {"url": "https://agentidentitycredentials.googleapis.com", "protocolBinding": "HTTP_JSON"},
        {"url": "https://agentidentitycredentials.mtls.googleapis.com", "protocolBinding": "HTTP_JSON"},
        {"url": "https://openidconnect.googleapis.com", "protocolBinding": "HTTP_JSON"}
    ]
}
with open("${TMP_EP}", "w") as f:
    json.dump(ep_payload, f, indent=2, ensure_ascii=False)
PYEOF

EP_SVC_URL="https://agentregistry.googleapis.com/v1alpha/projects/${PROJECT_ID}/locations/${LOCATION}/services/google-delegated-auth-apis"
EP_CODE=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer ${TOKEN}" "${EP_SVC_URL}")
if [[ "${EP_CODE}" == "200" ]]; then
  curl -s -X DELETE -H "Authorization: Bearer ${TOKEN}" "${EP_SVC_URL}" >/dev/null || true
  sleep 3
fi
curl -s -X POST \
  "https://agentregistry.googleapis.com/v1alpha/projects/${PROJECT_ID}/locations/${LOCATION}/services?serviceId=google-delegated-auth-apis" \
  -H "Authorization: Bearer ${TOKEN}" \
  -H "Content-Type: application/json" \
  -d @"${TMP_EP}" | python3 -m json.tool
rm -f "${TMP_EP}"

echo "=== Agent Identity 3LO AuthProvider Setup Complete ==="
