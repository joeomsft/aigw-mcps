

Your setup matches the official [1](coworker-citation://1) AI Gateway guide everywhere I checked. The 403 comes from the Easy Auth configuration on `mcp-echo`, which that guide doesn't cover. I changed no settings, and the fix was still outstanding at my last check.

## Your names vs. the guide's

I compared against [Access backends with user credentials](https://ai.gateway.azure.com/docs/toolservers/access-backends-with-user-credentials).

| Role | Guide's example | Yours |
|---|---|---|
| Token exchange app | `expenses-token-exchange` | `app-aigw-exchange` (`4fbb94e9-6355-41c7-929a-bad4a61c31a5`) |
| Backend scope | `api://11111111-…/Expenses.Read` | `api://06ada05a-51b8-4cba-9e32-3d35c86448a9/Tools.Read.All`, on `app-aigw-mcp` |
| Managed identity | `expenses-exchange-identity` | `id-aigw-to-mcp` |
| Gateway MCP server | `expenses-tools` | `mcp-echo` on `gw1` |
| Azure AI Gateway app | `18550318-e177-4205-a743-6816d6fcdc3f` | Same ID; it was missing from your tenant |

## What I did

| # | Step | What the guide asks for | What I found |
|---|---|---|---|
| 1 | Checked `app-aigw-exchange` | A `FederationApp.Access` scope, with the gateway app authorized for it | Matches |
| 2 | Checked its permissions | Delegated backend permission with admin consent | `Tools.Read.All` granted |
| 3 | Checked its credential | A federated credential for the managed identity | Present for `id-aigw-to-mcp`, no secret |
| 4 | Checked Easy Auth on `mcp-echo` | Only that the API validates tokens and authorizes users | **Restricted to specific client applications, but the list is empty** |
| 5 | Checked the gateway backend | OAuth 2.0, On behalf of, exchange app ID, identity and full scope | Matches |
| 6 | Ran **Validate** | Validate, then review any failed checks | Failed because the gateway app wasn't in your tenant |
| 7 | Opened the 11:50:14 AM trace | Not covered | The gateway accepted you; `mcp-echo` returned the 403 |
| 8 | Queried the Easy Auth logs | Not covered | "this principal does not match any of the allowed applications" |
| 9 | Reran **Validate** after your `az ad sp create` | Have an admin provision the gateway app if it's missing | Directory checks pass; the Easy Auth list was still empty |

## Where the guide stops

Microsoft's [Lab 33](https://azure.github.io/aigateway/labs/33-copilot-obo-mcp/) covers your topology, including Easy Auth on Container Apps. It puts the token exchange app in `allowedApplications`, because that app requests the backend token. For you, that is `4fbb94e9-…`, not the gateway's `18550318-…`.

Lab 33 also uses v2 tokens with the backend's client ID as the audience. Yours are v1 with the `api://` audience. I first suggested switching, then withdrew that because the logs pointed to the empty list.

## What I didn't confirm
- **Refused app:** the log doesn't name it. I inferred `4fbb94e9-…` from the OBO flow and your gateway settings.
- **Test client and your role:** I didn't inspect the client's `Data.All` consent or your AI Gateway Tools User role. The gateway did accept your call in the trace.
- **End-to-end success:** no tool call has succeeded yet.

## What's left
1. Add `4fbb94e9-6355-41c7-929a-bad4a61c31a5` to **Allowed client applications** in Easy Auth on `mcp-echo`.
2. Restart the active revision.
3. In **Test in catalog**, sign in with Microsoft Entra ID, connect and run a read-only tool.

Reply "make the fix" and I'll do these in your browser, then check the new trace.


Great, glad it's working, Joseph. That points to the empty **Allowed client applications** list as the cause of the 403, with `app-aigw-exchange` (`4fbb94e9-6355-41c7-929a-bad4a61c31a5`) as the caller Easy Auth was refusing. It also means you can leave your v1 token setup as it is. I'm going by your result here and haven't looked at the new trace.

If you reuse this pattern or take it to a customer:

- **Keep the client restriction on.** Listing only the exchange app means Easy Auth refuses tokens requested by any other app, so callers can't use their own app to go around the gateway.
- **Add the exchange app for each new backend.** Any other Container App behind Easy Auth with this restriction needs its gateway exchange app listed too, or you'll get the same 403.
- **Give other users access before they test.**  [1](coworker-citation://1)Each signed-in user needs runtime access to the MCP server on the gateway. [Lab 33](https://azure.github.io/aigateway/labs/33-copilot-obo-mcp/) uses the AI Gateway Tools User role for this, and says Owner and Contributor don't include it.
- **Provision the gateway app in each new tenant.** Run the same `az ad sp create --id 18550318-e177-4205-a743-6816d6fcdc3f` if **Validate** says it's missing.

The official guide doesn't mention the Easy Auth allowed-applications setting, so it may be worth passing that on to the AI Gateway docs team. I can draft that note, or turn this into a short setup checklist for customers.