#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deployment/env.sh
source "${SCRIPT_DIR}/env.sh"
load_project_env RESOURCE_GROUP LOCATION STORAGE_ACCOUNT_NAME FUNCTION_APP_NAME TENANT_ID \
  BACKEND_API_CLIENT_ID BACKEND_API_AUDIENCE GATEWAY_NAME MCP_SERVER_NAME SUBSCRIPTION_ID \
  FUNCTION_RUNTIME_VERSION MCP_SOURCE_NAMESPACE ALLOW_EXISTING_FUNCTION_APP_OVERWRITE

usage() {
  cat <<'EOF'
Deploy mcps/echo as an Entra-protected MCP Function App and register it with
Azure AI Gateway.

Required environment:
  RESOURCE_GROUP
  LOCATION
  STORAGE_ACCOUNT_NAME
  FUNCTION_APP_NAME
  TENANT_ID
  BACKEND_API_CLIENT_ID
  BACKEND_API_AUDIENCE
  GATEWAY_NAME
  MCP_SERVER_NAME

Optional:
  SUBSCRIPTION_ID
  FUNCTION_RUNTIME_VERSION       (default: 3.13)
  MCP_SOURCE_NAMESPACE           (default: echo)
  ALLOW_EXISTING_FUNCTION_APP_OVERWRITE=true

Configuration is loaded from the project-root .env file (copy .env.example
to .env first). Explicitly exported variables take precedence.
Prerequisites: Azure CLI, jq, Azure Functions Core Tools 4, the Azure AI
Gateway CLI extension, an existing backend API app registration with its
delegated scope configured, and the resources created by 00-deploy-aigw.sh.
The deployment operator also needs the OBO guide's secrets-retrieval
permission for the MCP server and Microsoft Graph Application.Read.All consent
for portal directory validation.
This script creates Azure resources when run. Publishing to an existing
Function App replaces its deployed function content; the explicit overwrite
flag is required for that case.
EOF
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  usage
  exit 0
fi

for name in RESOURCE_GROUP LOCATION STORAGE_ACCOUNT_NAME FUNCTION_APP_NAME TENANT_ID \
  BACKEND_API_CLIENT_ID BACKEND_API_AUDIENCE GATEWAY_NAME MCP_SERVER_NAME; do
  if [[ -z "${!name:-}" ]]; then
    usage >&2
    printf 'Missing required environment variable: %s\n' "$name" >&2
    exit 2
  fi
done

for command in az jq func; do
  if ! command -v "$command" >/dev/null 2>&1; then
    printf 'Required command not found: %s\n' "$command" >&2
    exit 1
  fi
done

if [[ ! "$STORAGE_ACCOUNT_NAME" =~ ^[a-z0-9]{3,24}$ ||
      ! "$FUNCTION_APP_NAME" =~ ^[A-Za-z0-9-]{2,60}$ ||
      ! "$GATEWAY_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,62}$ ||
      ! "$MCP_SERVER_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,62}$ ]]; then
  printf 'One or more resource names contain unsupported characters or lengths.\n' >&2
  exit 2
fi

if [[ -n "${SUBSCRIPTION_ID:-}" ]]; then
  az account set --subscription "$SUBSCRIPTION_ID"
fi

az account show --output none
active_tenant_id="$(az account show --query tenantId --output tsv)"
if [[ "$TENANT_ID" != "$active_tenant_id" ]]; then
  printf 'TENANT_ID must match the active Azure CLI tenant (%s).\n' "$active_tenant_id" >&2
  exit 1
fi
cloud_name="$(az cloud show --query name --output tsv)"
if [[ "$cloud_name" != "AzureCloud" ]]; then
  printf 'The documented OBO flow requires Azure commercial cloud; current cloud is %s.\n' "$cloud_name" >&2
  exit 1
fi

if ! az extension show --name aigateway --output none >/dev/null 2>&1; then
  printf 'Install the Azure AI Gateway CLI extension before running this script.\n' >&2
  exit 1
fi

az group show --name "$RESOURCE_GROUP" --output none

storage_list="$(az storage account list --resource-group "$RESOURCE_GROUP" --output json)"
storage_id="$(jq -r --arg name "$STORAGE_ACCOUNT_NAME" \
  '[.[] | select(.name == $name) | .id][0] // empty' <<<"$storage_list")"
if [[ -z "$storage_id" ]]; then
  az storage account create \
    --resource-group "$RESOURCE_GROUP" \
    --name "$STORAGE_ACCOUNT_NAME" \
    --location "$LOCATION" \
    --kind StorageV2 \
    --sku Standard_LRS \
    --https-only true \
    --allow-blob-public-access false \
    --output none
fi
storage_id="$(az storage account show \
  --resource-group "$RESOURCE_GROUP" \
  --name "$STORAGE_ACCOUNT_NAME" \
  --query id \
  --output tsv)"
persist_env_value STORAGE_ACCOUNT_RESOURCE_ID "$storage_id"

function_app_list="$(az functionapp list --resource-group "$RESOURCE_GROUP" --output json)"
existing_function_app_id="$(jq -r --arg name "$FUNCTION_APP_NAME" \
  '[.[] | select(.name == $name) | .id][0] // empty' <<<"$function_app_list")"
if [[ -n "$existing_function_app_id" &&
      "${ALLOW_EXISTING_FUNCTION_APP_OVERWRITE:-false}" != "true" ]]; then
  printf 'Function App already exists. Review it, then set ALLOW_EXISTING_FUNCTION_APP_OVERWRITE=true to publish into it.\n' >&2
  exit 1
fi

if [[ -z "$existing_function_app_id" ]]; then
  az functionapp create \
    --resource-group "$RESOURCE_GROUP" \
    --name "$FUNCTION_APP_NAME" \
    --storage-account "$STORAGE_ACCOUNT_NAME" \
    --flexconsumption-location "$LOCATION" \
    --runtime python \
    --runtime-version "${FUNCTION_RUNTIME_VERSION:-3.13}" \
    --functions-version 4 \
    --os-type Linux \
    --output none
fi

az functionapp config appsettings set \
  --resource-group "$RESOURCE_GROUP" \
  --name "$FUNCTION_APP_NAME" \
  --settings 'AzureFunctionsJobHost__extensions__mcp__system__webhookAuthorizationLevel=Anonymous' \
  --output none

site_id="$(az functionapp show \
  --resource-group "$RESOURCE_GROUP" \
  --name "$FUNCTION_APP_NAME" \
  --query id \
  --output tsv)"
persist_env_value FUNCTION_APP_RESOURCE_ID "$site_id"
auth_url="https://management.azure.com${site_id}/config/authsettingsV2?api-version=2022-03-01"
current_auth="$(az rest --method get --url "$auth_url" --output json)"
auth_body="$(jq -cn \
  --argjson current "$current_auth" \
  --arg client_id "$BACKEND_API_CLIENT_ID" \
  --arg issuer "https://login.microsoftonline.com/${TENANT_ID}/v2.0" \
  --arg audience "$BACKEND_API_AUDIENCE" '
  ($current.properties // {}) as $p
  | ($p.identityProviders // {}) as $providers
  | ($providers.azureActiveDirectory // {}) as $aad
  | {
      properties: ($p + {
        platform: (($p.platform // {}) + {enabled: true}),
        globalValidation: (($p.globalValidation // {}) + {
          requireAuthentication: true,
          unauthenticatedClientAction: "Return401"
        }),
        identityProviders: ($providers + {
          azureActiveDirectory: ($aad + {
            enabled: true,
            registration: (($aad.registration // {}) + {
              clientId: $client_id,
              openIdIssuer: $issuer
            }),
            validation: (($aad.validation // {}) + {
              allowedAudiences: ((($aad.validation.allowedAudiences // []) + [$audience]) | unique)
            })
          })
        })
      })
    }')"
az rest --method put --url "$auth_url" --body "$auth_body" --output none

(
  cd "${PROJECT_ROOT}/mcps/echo"
  func azure functionapp publish "$FUNCTION_APP_NAME" --build remote
)

mcp_source_namespace="${MCP_SOURCE_NAMESPACE:-echo}"
mcp_url="https://${FUNCTION_APP_NAME}.azurewebsites.net/runtime/webhooks/mcp"
persist_env_value MCP_ENDPOINT_URL "$mcp_url"
mcp_servers="$(az aigateway mcp list \
  --resource-group "$RESOURCE_GROUP" \
  --gateway-name "$GATEWAY_NAME" \
  --output json)"
existing_mcp_server="$(jq -r --arg name "$MCP_SERVER_NAME" \
  '[.[] | select(.name == $name) | .name][0] // empty' <<<"$mcp_servers")"
if [[ -z "$existing_mcp_server" ]]; then
  az aigateway mcp create \
    --resource-group "$RESOURCE_GROUP" \
    --gateway-name "$GATEWAY_NAME" \
    --name "$MCP_SERVER_NAME" \
    --display-name "$MCP_SERVER_NAME" \
    --kind mcp \
    --namespace "$mcp_source_namespace" \
    --transport streamableHttp \
    --url "$mcp_url" \
    --output none
else
  printf 'Reusing MCP server registration %s; existing sources are not overwritten.\n' "$MCP_SERVER_NAME"
fi

cat <<EOF
Echo MCP endpoint: ${mcp_url}
Backend audience configured in Easy Auth: ${BACKEND_API_AUDIENCE}
Generated resource IDs and the endpoint URL were saved to ${PROJECT_ENV_FILE}.

Finish the documented OBO profile in the AI Gateway portal:
  MCP servers > ${MCP_SERVER_NAME} > Overview > backend row menu > Edit
  Authentication: OAuth 2.0
  OAuth profile: On behalf of
  Token exchange app client ID: your preconfigured exchange app
  Managed identity: the identity created by 00-deploy-aigw.sh
  Backend API scope: one explicit, fully qualified delegated scope (not .default)

The exchange app's FederationApp.Access scope, gateway preauthorization,
backend delegated consent, and caller Data.All consent must be prepared as
described in https://ai.gateway.azure.com/docs/toolservers/access-backends-with-user-credentials.
Then run 02-configure-obo.sh for the supported identity-federation and
backend-permission CLI steps.

The current echo tool returns a fixed greeting. Easy Auth validates the
backend token, but this sample does not enforce delegated scopes or authorize
access to per-user data.
EOF