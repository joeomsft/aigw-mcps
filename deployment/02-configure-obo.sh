#!/usr/bin/env bash
set -euo pipefail

# Prevent Git Bash/MSYS from rewriting Azure resource IDs passed to native commands.
export MSYS_NO_PATHCONV=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deployment/env.sh
source "${SCRIPT_DIR}/env.sh"
load_project_env RESOURCE_GROUP OBO_IDENTITY_NAME EXCHANGE_APP_CLIENT_ID \
  BACKEND_API_CLIENT_ID BACKEND_SCOPE_NAME SUBSCRIPTION_ID FEDERATED_CREDENTIAL_NAME \
  GRANT_BACKEND_ADMIN_CONSENT AI_GATEWAY_APPLICATION_ID

usage() {
  cat <<'EOF'
Prepare the exchange application's user-assigned-identity trust and delegated
permission for Azure AI Gateway OBO.

Required environment:
  RESOURCE_GROUP
  OBO_IDENTITY_NAME
  EXCHANGE_APP_CLIENT_ID
  BACKEND_API_CLIENT_ID
  BACKEND_SCOPE_NAME

Optional:
  SUBSCRIPTION_ID
  FEDERATED_CREDENTIAL_NAME   (default: aigateway-obo-uami)
  GRANT_BACKEND_ADMIN_CONSENT=true
  AI_GATEWAY_APPLICATION_ID    (default: documented Azure AI Gateway app ID)

Configuration is loaded from the project-root .env file (copy .env.example
to .env first). Explicitly exported variables take precedence.
Prerequisites: Azure CLI, jq, an active az login, and the Azure AI Gateway CLI
extension. The exchange app must already expose FederationApp.Access and
preauthorize the Azure AI Gateway application. The backend app must expose
the requested delegated scope. Admin consent is not granted unless explicitly
enabled with GRANT_BACKEND_ADMIN_CONSENT=true. The operator also needs the
OBO guide's secrets-retrieval permission for the MCP server and Microsoft
Graph Application.Read.All consent for portal directory validation.
EOF
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  usage
  exit 0
fi

for name in RESOURCE_GROUP OBO_IDENTITY_NAME EXCHANGE_APP_CLIENT_ID \
  BACKEND_API_CLIENT_ID BACKEND_SCOPE_NAME; do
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

if [[ ! "$EXCHANGE_APP_CLIENT_ID" =~ ^[0-9a-fA-F-]{36}$ ||
      ! "$BACKEND_API_CLIENT_ID" =~ ^[0-9a-fA-F-]{36}$ ]]; then
  printf 'Exchange and backend application client IDs must be GUIDs.\n' >&2
  exit 2
fi

if [[ ! "$BACKEND_SCOPE_NAME" =~ ^[A-Za-z0-9._-]+$ ]]; then
  printf 'BACKEND_SCOPE_NAME must be the scope value, not its full URI.\n' >&2
  exit 2
fi
if [[ "${GRANT_BACKEND_ADMIN_CONSENT:-false}" != "true" &&
      "${GRANT_BACKEND_ADMIN_CONSENT:-false}" != "false" ]]; then
  printf 'GRANT_BACKEND_ADMIN_CONSENT must be true or false.\n' >&2
  exit 2
fi

if [[ -n "${SUBSCRIPTION_ID:-}" ]]; then
  az account set --subscription "$SUBSCRIPTION_ID"
fi

az account show --output none
tenant_id="$(az account show --query tenantId --output tsv)"
cloud_name="$(az cloud show --query name --output tsv)"
if [[ "$cloud_name" != "AzureCloud" ]]; then
  printf 'The documented OBO flow requires Azure commercial cloud; current cloud is %s.\n' "$cloud_name" >&2
  exit 1
fi
gateway_application_id="${AI_GATEWAY_APPLICATION_ID:-18550318-e177-4205-a743-6816d6fcdc3f}"
credential_name="${FEDERATED_CREDENTIAL_NAME:-aigateway-obo-uami}"

if ! az extension show --name aigateway --output none >/dev/null 2>&1; then
  printf 'Install the Azure AI Gateway CLI extension before running this script.\n' >&2
  exit 1
fi

identity="$(az identity show \
  --resource-group "$RESOURCE_GROUP" \
  --name "$OBO_IDENTITY_NAME" \
  --output json)"
identity_id="$(jq -r '.id' <<<"$identity")"
identity_client_id="$(jq -r '.clientId' <<<"$identity")"
identity_principal_id="$(jq -r '.principalId' <<<"$identity")"
if [[ -z "$identity_principal_id" || "$identity_principal_id" == "null" ]]; then
  printf 'The user-assigned identity has no principal ID yet; retry after provisioning completes.\n' >&2
  exit 1
fi
persist_env_value OBO_IDENTITY_RESOURCE_ID "$identity_id"
persist_env_value OBO_IDENTITY_CLIENT_ID "$identity_client_id"
persist_env_value OBO_IDENTITY_PRINCIPAL_ID "$identity_principal_id"

exchange_app="$(az ad app show --id "$EXCHANGE_APP_CLIENT_ID" --output json)"
exchange_scope_id="$(jq -r '
  [.api.oauth2PermissionScopes[]? | select(.value == "FederationApp.Access" and .isEnabled == true) | .id]
  | if length == 1 then .[0] else empty end
' <<<"$exchange_app")"
exchange_app_uri="$(jq -r --arg uri "api://${EXCHANGE_APP_CLIENT_ID}" \
  '(.identifierUris // []) | index($uri) != null' <<<"$exchange_app")"
gateway_preauthorized="$(jq -e \
  --arg gateway_app "$gateway_application_id" \
  --arg scope_id "$exchange_scope_id" '
  any(.api.preAuthorizedApplications[]?;
    .appId == $gateway_app and
    ((.delegatedPermissionIds // []) | index($scope_id) != null)
  )
' <<<"$exchange_app" 2>/dev/null || true)"
if [[ "$exchange_app_uri" != "true" || -z "$exchange_scope_id" ||
      "$gateway_preauthorized" != "true" ]]; then
  cat >&2 <<EOF
The exchange application is not ready for gateway OBO. In the Entra admin center:
  1. Set its Application ID URI to api://${EXCHANGE_APP_CLIENT_ID}.
  2. Expose one enabled delegated scope named FederationApp.Access.
  3. Add Azure AI Gateway application ${gateway_application_id} as an authorized client for that scope.
Then rerun this script.
EOF
  exit 1
fi

backend_app="$(az ad app show --id "$BACKEND_API_CLIENT_ID" --output json)"
backend_scope_id="$(jq -r --arg scope "$BACKEND_SCOPE_NAME" '
  [.api.oauth2PermissionScopes[]? | select(.value == $scope and .isEnabled == true) | .id]
  | if length == 1 then .[0] else empty end
' <<<"$backend_app")"
backend_scope_uri="$(jq -r --arg scope "$BACKEND_SCOPE_NAME" '
  [.identifierUris[]? as $uri
   | .api.oauth2PermissionScopes[]?
   | select(.value == $scope and .isEnabled == true)
   | "\($uri)/\(.value)"]
  | if length == 1 then .[0] else empty end
' <<<"$backend_app")"
if [[ -z "$backend_scope_id" || -z "$backend_scope_uri" ]]; then
  printf 'Backend app must expose exactly one enabled delegated scope named %s and an Application ID URI.\n' "$BACKEND_SCOPE_NAME" >&2
  exit 1
fi
persist_env_value BACKEND_SCOPE_URI "$backend_scope_uri"

required_access="$(jq -r \
  --arg resource_app "$BACKEND_API_CLIENT_ID" \
  --arg scope_id "$backend_scope_id" '
  any(.requiredResourceAccess[]?;
    .resourceAppId == $resource_app and
    any(.resourceAccess[]?; .id == $scope_id and .type == "Scope")
  )
' <<<"$exchange_app" 2>/dev/null || true)"
if [[ "$required_access" != "true" ]]; then
  az ad app permission add \
    --id "$EXCHANGE_APP_CLIENT_ID" \
    --api "$BACKEND_API_CLIENT_ID" \
    --api-permissions "${backend_scope_id}=Scope" \
    --output none
fi

federated_credentials="$(az ad app federated-credential list \
  --id "$EXCHANGE_APP_CLIENT_ID" \
  --output json)"
existing_credential="$(jq -c --arg name "$credential_name" \
  '[.[] | select(.name == $name)][0] // empty' <<<"$federated_credentials")"
issuer="https://login.microsoftonline.com/${tenant_id}/v2.0"
if [[ -n "$existing_credential" ]]; then
  if ! jq -e \
    --arg issuer "$issuer" \
    --arg subject "$identity_principal_id" '
    .issuer == $issuer and
    .subject == $subject and
    (.audiences // []) == ["api://AzureADTokenExchange"]
  ' <<<"$existing_credential" >/dev/null; then
    printf 'Federated credential %s already exists with different trust values; refusing to overwrite it.\n' "$credential_name" >&2
    exit 1
  fi
  printf 'Reusing matching federated credential: %s\n' "$credential_name"
else
  credential_parameters="$(jq -cn \
    --arg name "$credential_name" \
    --arg issuer "$issuer" \
    --arg subject "$identity_principal_id" \
    '{
      name: $name,
      issuer: $issuer,
      subject: $subject,
      description: "Azure AI Gateway OBO token exchange",
      audiences: ["api://AzureADTokenExchange"]
    }')"
  az ad app federated-credential create \
    --id "$EXCHANGE_APP_CLIENT_ID" \
    --parameters "$credential_parameters" \
    --output none
fi

if [[ "${GRANT_BACKEND_ADMIN_CONSENT:-false}" == "true" ]]; then
  backend_service_principals="$(az ad sp list \
    --filter "appId eq '${BACKEND_API_CLIENT_ID}'" \
    --output json)"
  backend_service_principal_id="$(jq -r '.[0].id // empty' <<<"$backend_service_principals")"
  if [[ -z "$backend_service_principal_id" ]]; then
    backend_service_principal_id="$(az ad sp create \
      --id "$BACKEND_API_CLIENT_ID" \
      --query id \
      --output tsv)"
  fi
  client_service_principals="$(az ad sp list \
    --filter "appId eq '${EXCHANGE_APP_CLIENT_ID}'" \
    --output json)"
  client_service_principal_id="$(jq -r '.[0].id // empty' <<<"$client_service_principals")"
  if [[ -z "$client_service_principal_id" ]]; then
    az ad sp create --id "$EXCHANGE_APP_CLIENT_ID" --output none
  fi
  grants="$(az ad app permission list-grants \
    --id "$EXCHANGE_APP_CLIENT_ID" \
    --output json)"
  already_granted="$(jq -r \
    --arg resource_id "$backend_service_principal_id" \
    --arg scope "$BACKEND_SCOPE_NAME" '
    any(.[]?;
      .resourceId == $resource_id and
      .consentType == "AllPrincipals" and
      ((.scope // "") | split(" ") | index($scope) != null)
    )
  ' <<<"$grants")"
  if [[ "$already_granted" != "true" ]]; then
    az ad app permission grant \
      --id "$EXCHANGE_APP_CLIENT_ID" \
      --api "$BACKEND_API_CLIENT_ID" \
      --scope "$BACKEND_SCOPE_NAME" \
      --consent-type AllPrincipals \
      --output none
  fi
else
  printf 'Backend delegated admin consent remains pending. After reviewing the scope, an authorized administrator can run:\n'
  printf '  az ad app permission grant --id %s --api %s --scope %s --consent-type AllPrincipals\n' \
    "$EXCHANGE_APP_CLIENT_ID" "$BACKEND_API_CLIENT_ID" "$BACKEND_SCOPE_NAME"
fi

cat <<EOF
Configured identity federation for exchange app ${EXCHANGE_APP_CLIENT_ID}.
UAMI client ID: ${identity_client_id}
UAMI principal/object ID: ${identity_principal_id}
Requested backend scope: ${backend_scope_uri}
Generated identity and scope values were saved to ${PROJECT_ENV_FILE}.

The guide specifies the remaining MCP backend profile in the Azure AI Gateway
portal; the installed CLI does not expose an OBO profile field:
  MCP servers > select server > Overview > backend row menu > Edit
  Authentication: OAuth 2.0; OAuth profile: On behalf of
  Token exchange app client ID: ${EXCHANGE_APP_CLIENT_ID}
  Managed identity: ${OBO_IDENTITY_NAME}
  Backend API scope: the complete, explicit scope URI (not .default)

The calling MCP client separately needs delegated Data.All consent for
https://ai.gateway.azure.com/Data.All and the signed-in test user needs
runtime access to the MCP server and authorization to the backend data.
See https://ai.gateway.azure.com/docs/toolservers/access-backends-with-user-credentials
EOF
