#!/usr/bin/env bash
set -euo pipefail

# Prevent Git Bash/MSYS from rewriting Azure resource IDs passed to native commands.
export MSYS_NO_PATHCONV=1
# Azure Container Apps' source build streams ACR logs through Python/colorama.
# Force UTF-8 for those logs because Windows terminals may otherwise use cp1252.
export PYTHONUTF8=1
export PYTHONIOENCODING=UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deployment/env.sh
source "${SCRIPT_DIR}/env.sh"
load_project_env RESOURCE_GROUP LOCATION CONTAINER_APP_NAME TENANT_ID \
  BACKEND_API_CLIENT_ID BACKEND_API_AUDIENCE GATEWAY_NAME MCP_SERVER_NAME SUBSCRIPTION_ID \
  MCP_SOURCE_NAMESPACE

usage() {
  cat <<'EOF'
Deploy mcps/echo-aca as an Entra-protected Azure Container App and register it
with Azure AI Gateway.

Required environment:
  RESOURCE_GROUP
  LOCATION
  CONTAINER_APP_NAME
  TENANT_ID
  BACKEND_API_CLIENT_ID
  BACKEND_API_AUDIENCE
  GATEWAY_NAME
  MCP_SERVER_NAME

Optional:
  SUBSCRIPTION_ID
  MCP_SOURCE_NAMESPACE           (default: echo)

Configuration is loaded from the project-root .env file (copy .env.example
to .env first). Explicitly exported variables take precedence.
Prerequisites: Azure CLI with the Container Apps extension, jq, an active az
login, permission to register resource providers and create container
registries, the Azure AI Gateway CLI extension, an existing backend API app
registration with its delegated scope configured, and the resources created
by 00-deploy-aigw.sh. The deployment operator also needs the OBO guide's
secrets-retrieval permission for the MCP server and Microsoft Graph
Application.Read.All consent for portal directory validation.
This script creates or updates Azure resources when run. Updating an existing
Container App deploys a new revision.
EOF
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  usage
  exit 0
fi

for name in RESOURCE_GROUP LOCATION CONTAINER_APP_NAME TENANT_ID \
  BACKEND_API_CLIENT_ID BACKEND_API_AUDIENCE GATEWAY_NAME MCP_SERVER_NAME; do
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

if ! az extension show --name containerapp --output none >/dev/null 2>&1; then
  printf 'Install the Azure Container Apps CLI extension before running this script.\n' >&2
  exit 1
fi

if ! az extension show --name aigateway --output none >/dev/null 2>&1; then
  printf 'Install the Azure AI Gateway CLI extension before running this script.\n' >&2
  exit 1
fi

if [[ ! "$CONTAINER_APP_NAME" =~ ^[a-z][a-z0-9-]{0,30}[a-z0-9]$ ||
      "$CONTAINER_APP_NAME" == *--* ||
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
container_registry_provider_state="$(az provider show \
  --namespace Microsoft.ContainerRegistry \
  --query registrationState \
  --output tsv)"
if [[ "$container_registry_provider_state" != "Registered" ]]; then
  printf 'Registering Microsoft.ContainerRegistry in subscription...\n'
  az provider register \
    --namespace Microsoft.ContainerRegistry \
    --wait \
    --output none
fi
cloud_name="$(az cloud show --query name --output tsv)"
if [[ "$cloud_name" != "AzureCloud" ]]; then
  printf 'The documented OBO flow requires Azure commercial cloud; current cloud is %s.\n' "$cloud_name" >&2
  exit 1
fi

az group show --name "$RESOURCE_GROUP" --output none

container_app_list="$(az containerapp list --resource-group "$RESOURCE_GROUP" --output json)"
existing_container_app_id="$(jq -r --arg name "$CONTAINER_APP_NAME" \
  '[.[] | select(.name == $name) | .id][0] // empty' <<<"$container_app_list")"
container_app_source="${PROJECT_ROOT}/mcps/echo-aca"
if command -v cygpath >/dev/null 2>&1; then
  container_app_source="$(cygpath -w "$container_app_source")"
fi

registry_list="$(az acr list \
  --resource-group "$RESOURCE_GROUP" \
  --output json)"
registry_name="$(jq -r '.[0].name // empty' <<<"$registry_list")"
if [[ -z "$registry_name" ]]; then
  registry_name="${CONTAINER_APP_NAME//-/}acr"
  registry_name="${registry_name:0:50}"
  az acr create \
    --resource-group "$RESOURCE_GROUP" \
    --name "$registry_name" \
    --sku Basic \
    --output none
fi
registry_server="$(az acr show \
  --resource-group "$RESOURCE_GROUP" \
  --name "$registry_name" \
  --query loginServer \
  --output tsv)"
image_name="mcp-echo:latest"
az acr build \
  --registry "$registry_name" \
  --image "$image_name" \
  --file "${container_app_source}/Dockerfile" \
  --no-logs \
  "$container_app_source"

container_app_up_args=(
  --resource-group "$RESOURCE_GROUP"
  --name "$CONTAINER_APP_NAME"
  --location "$LOCATION"
  --image "${registry_server}/${image_name}"
  --registry-server "$registry_server"
  --registry-identity system
  --ingress internal
  --target-port 8000
)
if [[ -n "$existing_container_app_id" ]]; then
  existing_environment_id="$(az containerapp show \
    --resource-group "$RESOURCE_GROUP" \
    --name "$CONTAINER_APP_NAME" \
    --query properties.managedEnvironmentId \
    --output tsv)"
  if [[ -z "$existing_environment_id" ]]; then
    printf 'Could not determine the managed environment for Container App %s.\n' "$CONTAINER_APP_NAME" >&2
    exit 1
  fi
  container_app_up_args+=(--environment "$existing_environment_id")
fi

az containerapp up "${container_app_up_args[@]}" >/dev/null

container_app_details="$(az containerapp show \
  --resource-group "$RESOURCE_GROUP" \
  --name "$CONTAINER_APP_NAME" \
  --output json)"
container_app_id="$(jq -r '.id // empty' <<<"$container_app_details")"
if [[ -z "$container_app_id" ]]; then
  printf 'Could not determine the Container App resource ID for probe configuration.\n' >&2
  exit 1
fi
probe_patch="$(jq -c '
  .properties.template.containers[0] |= del(.imageType)
  | .properties.template.containers[0].probes = [
    {
      type: "Startup",
      tcpSocket: { port: 8000 },
      initialDelaySeconds: 5,
      periodSeconds: 10,
      timeoutSeconds: 5,
      failureThreshold: 30,
      successThreshold: 1
    },
    {
      type: "Liveness",
      tcpSocket: { port: 8000 },
      initialDelaySeconds: 10,
      periodSeconds: 30,
      timeoutSeconds: 5,
      failureThreshold: 3,
      successThreshold: 1
    },
    {
      type: "Readiness",
      tcpSocket: { port: 8000 },
      initialDelaySeconds: 5,
      periodSeconds: 10,
      timeoutSeconds: 5,
      failureThreshold: 3,
      successThreshold: 1
    }
  ]
  | { properties: { template: { containers: .properties.template.containers } } }
' <<<"$container_app_details")"
az rest \
  --method patch \
  --url "${container_app_id}?api-version=2025-01-01" \
  --headers "Content-Type=application/json" \
  --body "$probe_patch" \
  --output none

az containerapp auth microsoft update \
  --resource-group "$RESOURCE_GROUP" \
  --name "$CONTAINER_APP_NAME" \
  --client-id "$BACKEND_API_CLIENT_ID" \
  --issuer "https://login.microsoftonline.com/${TENANT_ID}/v2.0" \
  --allowed-audiences "$BACKEND_API_AUDIENCE" \
  --yes \
  --output none
az containerapp auth update \
  --resource-group "$RESOURCE_GROUP" \
  --name "$CONTAINER_APP_NAME" \
  --enabled true \
  --unauthenticated-client-action Return401 \
  --require-https true \
  --output none
az containerapp ingress enable \
  --resource-group "$RESOURCE_GROUP" \
  --name "$CONTAINER_APP_NAME" \
  --type external \
  --target-port 8000 \
  --transport http \
  --allow-insecure false \
  --output none

container_app_details="$(az containerapp show \
  --resource-group "$RESOURCE_GROUP" \
  --name "$CONTAINER_APP_NAME" \
  --output json)"
container_app_environment_id="$(jq -r '.properties.managedEnvironmentId // empty' \
  <<<"$container_app_details")"
container_app_fqdn="$(jq -r '.properties.configuration.ingress.fqdn // empty' \
  <<<"$container_app_details")"
if [[ -z "$container_app_id" || -z "$container_app_environment_id" || -z "$container_app_fqdn" ]]; then
  printf 'Could not determine the Container App resource ID, environment, or ingress FQDN.\n' >&2
  exit 1
fi
persist_env_value CONTAINER_APP_RESOURCE_ID "$container_app_id"
persist_env_value CONTAINER_APP_ENVIRONMENT_RESOURCE_ID "$container_app_environment_id"

mcp_source_namespace="${MCP_SOURCE_NAMESPACE:-echo}"
mcp_url="https://${container_app_fqdn}/mcp"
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
  mcp_sources="$(az aigateway mcp source list \
    --resource-group "$RESOURCE_GROUP" \
    --gateway-name "$GATEWAY_NAME" \
    --tool-server-name "$MCP_SERVER_NAME" \
    --output json)"
  if jq -e --arg namespace "$mcp_source_namespace" \
    '.[] | select(.namespace == $namespace)' <<<"$mcp_sources" >/dev/null; then
    updated_mcp_sources="$(jq \
      --arg namespace "$mcp_source_namespace" \
      --arg url "$mcp_url" '
      map(
        del(.id)
        |
        if .namespace == $namespace then
          .kind = "mcp"
          | .mcp = (((.mcp // {}) | del(.endpoint)) + {
            url: $url,
            transport: "streamableHttp"
          })
          | del(.openApi, .open_api)
        else
          .
        end
      )' <<<"$mcp_sources")"
    az aigateway mcp update \
      --resource-group "$RESOURCE_GROUP" \
      --gateway-name "$GATEWAY_NAME" \
      --name "$MCP_SERVER_NAME" \
      --endpoints "$updated_mcp_sources" \
      --output none
    printf 'Updated MCP source %s on registration %s.\n' "$mcp_source_namespace" "$MCP_SERVER_NAME"
  else
    az aigateway mcp source add \
      --resource-group "$RESOURCE_GROUP" \
      --gateway-name "$GATEWAY_NAME" \
      --tool-server-name "$MCP_SERVER_NAME" \
      --namespace "$mcp_source_namespace" \
      --kind mcp \
      --url "$mcp_url" \
      --transport streamableHttp \
      --output none
  fi
fi

cat <<EOF
Echo MCP endpoint: ${mcp_url}
Backend audience configured in Container Apps Easy Auth: ${BACKEND_API_AUDIENCE}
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

The current echo tool returns the message supplied by the caller. Easy Auth
validates the backend token, but this sample does not enforce delegated
scopes or authorize access to per-user data.
EOF
