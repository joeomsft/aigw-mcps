#!/usr/bin/env bash
set -euo pipefail

# Prevent Git Bash/MSYS from rewriting Azure resource IDs passed to native commands.
export MSYS_NO_PATHCONV=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deployment/env.sh
source "${SCRIPT_DIR}/env.sh"
load_project_env RESOURCE_GROUP LOCATION GATEWAY_NAME OBO_IDENTITY_NAME SUBSCRIPTION_ID

usage() {
  cat <<'EOF'
Create an Azure AI Gateway and attach the user-assigned identity used by OBO.

Required environment:
  RESOURCE_GROUP
  LOCATION
  GATEWAY_NAME
  OBO_IDENTITY_NAME

Optional:
  SUBSCRIPTION_ID

Configuration is loaded from the project-root .env file (copy .env.example
to .env first). Explicitly exported variables take precedence.
Prerequisites: Azure CLI, jq, an active az login, and the Azure AI Gateway CLI
extension. This script creates Azure resources when run.
EOF
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  usage
  exit 0
fi

for name in RESOURCE_GROUP LOCATION GATEWAY_NAME OBO_IDENTITY_NAME; do
  if [[ -z "${!name:-}" ]]; then
    usage >&2
    printf 'Missing required environment variable: %s\n' "$name" >&2
    exit 2
  fi
done

for command in az jq; do
  if ! command -v "$command" >/dev/null 2>&1; then
    printf 'Required command not found: %s\n' "$command" >&2
    exit 1
  fi
done

if [[ ! "$GATEWAY_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,62}$ ||
      ! "$OBO_IDENTITY_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,62}$ ]]; then
  printf 'Gateway and identity names must use letters, numbers, and hyphens.\n' >&2
  exit 2
fi

if [[ -n "${SUBSCRIPTION_ID:-}" ]]; then
  az account set --subscription "$SUBSCRIPTION_ID"
fi

az account show --output none
cloud_name="$(az cloud show --query name --output tsv)"
if [[ "$cloud_name" != "AzureCloud" ]]; then
  printf 'The documented OBO flow requires Azure commercial cloud; current cloud is %s.\n' "$cloud_name" >&2
  exit 1
fi

if ! az extension show --name aigateway --output none >/dev/null 2>&1; then
  printf 'Install the Azure AI Gateway CLI extension before running this script.\n' >&2
  printf 'See https://ai.gateway.azure.com/docs/resources/cli-reference\n' >&2
  exit 1
fi

az group create \
  --name "$RESOURCE_GROUP" \
  --location "$LOCATION" \
  --output none

gateway_list="$(az aigateway list --resource-group "$RESOURCE_GROUP" --output json)"
gateway_id="$(jq -r --arg name "$GATEWAY_NAME" \
  '[.[] | select(.name == $name) | .id][0] // empty' <<<"$gateway_list")"
if [[ -z "$gateway_id" ]]; then
  az aigateway create \
    --resource-group "$RESOURCE_GROUP" \
    --name "$GATEWAY_NAME" \
    --location "$LOCATION" \
    --output none
  gateway_id="$(az aigateway show \
    --resource-group "$RESOURCE_GROUP" \
    --name "$GATEWAY_NAME" \
    --query id \
    --output tsv)"
else
  printf 'Reusing AI Gateway: %s\n' "$gateway_id"
fi

identity_list="$(az identity list --resource-group "$RESOURCE_GROUP" --output json)"
identity_id="$(jq -r --arg name "$OBO_IDENTITY_NAME" \
  '[.[] | select(.name == $name) | .id][0] // empty' <<<"$identity_list")"
if [[ -z "$identity_id" ]]; then
  identity_id="$(az identity create \
    --resource-group "$RESOURCE_GROUP" \
    --name "$OBO_IDENTITY_NAME" \
    --location "$LOCATION" \
    --query id \
    --output tsv)"
else
  printf 'Reusing user-assigned identity: %s\n' "$identity_id"
fi

az aigateway identity assign \
  --resource-group "$RESOURCE_GROUP" \
  --gateway-name "$GATEWAY_NAME" \
  --user-assigned "$identity_id" \
  --output none

identity_details="$(az identity show \
  --resource-group "$RESOURCE_GROUP" \
  --name "$OBO_IDENTITY_NAME" \
  --output json)"
identity_client_id="$(jq -r '.clientId' <<<"$identity_details")"
identity_principal_id="$(jq -r '.principalId' <<<"$identity_details")"
persist_env_value GATEWAY_RESOURCE_ID "$gateway_id"
persist_env_value OBO_IDENTITY_RESOURCE_ID "$identity_id"
persist_env_value OBO_IDENTITY_CLIENT_ID "$identity_client_id"
persist_env_value OBO_IDENTITY_PRINCIPAL_ID "$identity_principal_id"
printf 'AI Gateway: %s\n' "$gateway_id"
printf 'OBO identity client ID: %s\n' "$identity_client_id"
printf 'OBO identity principal/object ID: %s\n' "$identity_principal_id"
printf 'Generated resource IDs were saved to %s.\n' "$PROJECT_ENV_FILE"
printf 'Next: prepare the exchange app and backend delegated scope, then run 02-configure-obo.sh.\n'