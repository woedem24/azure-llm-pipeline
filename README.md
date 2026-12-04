# Azure Serverless LLM Pipeline

I'm a Systems Administrator working toward a Cloud Solutions Architect role.

The idea was simple: build something that uses real Azure services in a way that reflects how cloud workloads actually get designed — event-driven, serverless, identity-first security, AI integration. Not a tutorial. Not a sandbox. Something deployed and running.

---

## What It Does

You drop a text file into Azure Blob Storage. Event Grid publishes a `BlobCreated` event to a Storage Queue, an Azure Function picks it up, sends the document to GPT-4o for analysis, and saves the results to Cosmos DB. No servers to manage, no polling loop.

The AI analysis returns:
- A plain-English summary
- Up to 5 key takeaways
- Sentiment (positive / neutral / negative)
- Named entities (people, orgs, locations)
- Token usage, plus a word count computed in Python — language models
  can't count reliably, and `len(content.split())` is exact and free

Results are retrievable anytime via a built-in HTTP endpoint.

---

## Architecture

```mermaid
flowchart LR
    U["Upload .txt"] --> B[("Blob Storage<br/>input-documents")]
    B -- BlobCreated --> EG["Event Grid<br/>system topic"]
    EG -- "delivers as its own<br/>managed identity" --> Q[["Storage Queue<br/>document-events"]]
    Q --> F["Azure Function<br/>Flex Consumption · Python 3.12"]
    Q -. "3 failed attempts" .-> P[["document-events-poison"]]
    F -- "Entra ID token" --> AOAI["Azure OpenAI<br/>GPT-4o"]
    F -- "Entra ID token" --> C[("Cosmos DB<br/>serverless")]
    F -- "Entra ID token" --> AI["Application Insights"]
    C --> R["GET /api/results/{name}"]
```

### Zero secrets — every hop is Entra ID

There is no API key, connection string or storage key anywhere in this
project: not in code, app settings, Key Vault or Terraform state. The
Function App's system-assigned managed identity gets a token for each
service, and access comes from role assignments in `terraform/main.tf`:

| Caller | Target | Role | Key-based access |
|--------|--------|------|------------------|
| Function App | Storage (host, app package, input blobs) | Storage Blob Data Owner | `shared_access_key_enabled = false` |
| Function App | Storage Queue | Storage Queue Data Contributor | (same account) |
| Function App | Azure OpenAI | Cognitive Services OpenAI User | Disable on the OpenAI account (see below) |
| Function App | Cosmos DB | Cosmos DB Built-in Data Contributor | `local_authentication_enabled = false` |
| Function App | Application Insights | Monitoring Metrics Publisher | `local_authentication_enabled = false` |
| Event Grid topic | Storage Queue | Storage Queue Data Message Sender | — |

Because nothing accepts a key, there is nothing to leak, rotate, or store
in a vault, so the project no longer has a Key Vault at all.

The one platform-managed credential left is the function key on the HTTP
results endpoint (`AuthLevel.FUNCTION`), which Azure generates and stores.

### Why a queue between Event Grid and the function

Flex Consumption only supports event-driven blob triggers, and the direct
Event Grid → Function webhook authenticates with a function system key.
Routing through a queue keeps the path keyless, buffers bursts, and gives
failed documents somewhere to go: after 3 attempts a message moves to
`document-events-poison` instead of disappearing.

### Failure handling

- **Deterministic failures** (model refusal, truncated or invalid JSON,
  non-UTF-8, oversized, empty) are logged and the message is completed —
  retrying would only pay for the same failure again.
- **Transient failures** (throttling, timeouts, Cosmos 5xx) propagate, so the
  queue redelivers.
- **Writes are idempotent.** The Cosmos `id` is a hash of blob name + ETag, so a
  redelivered message upserts the same record instead of writing a duplicate.
- **Size is checked before download**, from blob properties, so an oversized
  upload costs one HEAD request.

---

## Stack

| Layer | Service |
|-------|---------|
| Compute | Azure Functions, Flex Consumption (FC1) |
| Eventing | Event Grid system topic → Storage Queue |
| AI | Azure OpenAI — GPT-4o |
| Storage | Azure Blob Storage |
| Database | Azure Cosmos DB (serverless) |
| Identity | System-assigned managed identity + Azure RBAC / Cosmos data-plane RBAC |
| Monitoring | Application Insights (Entra ID ingestion) |
| IaC | Terraform (azurerm + azapi), remote state with Entra ID auth |
| CI | GitHub Actions — pytest, `terraform validate`, checkov |

---

## Running It Locally

Local runs use the same code path as Azure: `DefaultAzureCredential` falls
back to your `az login` session, so you need the same roles the Function App
has. Terraform grants them to whoever runs `apply` (`grant_deployer_data_access`),
except on the OpenAI account, which Terraform doesn't own:

```bash
az role assignment create --role "Cognitive Services OpenAI User" \
  --assignee $(az ad signed-in-user show --query id -o tsv) \
  --scope <openai_resource_id>
```

```bash
git clone https://github.com/woedem24/azure-llm-pipeline
cd azure-llm-pipeline
python -m venv .venv && source .venv/bin/activate
pip install -r requirements-dev.txt
pytest tests/                      # no Azure needed
cp local.settings.json.example local.settings.json   # endpoints only, no keys
func start
```

Upload a document — also keyless:

```bash
az storage blob upload --auth-mode login \
  --account-name <prefix>sa -c input-documents -f sample.txt -n sample.txt
```

---

## What I Actually Struggled With

This section exists because anyone can copy a tutorial. Here's where things broke:

- **Blob receipts** — Azure writes a receipt after 3 failed executions so it stops retrying. I spent a while uploading new files and wondering why nothing fired, not realising all my test files were permanently skipped. Fixed by deleting the receipt blobs and understanding the at-least-once delivery guarantee.

- **Connection string format** — The Cosmos DB connection string I stored in Key Vault was just the endpoint URL, not the full `AccountEndpoint=...;AccountKey=...` format the SDK expects. The error message wasn't obvious. Took longer than I'd like to admit. (The project has since dropped connection strings entirely — see "Zero secrets" above.)

- **Mac to Linux deployment** — Local packages compiled for ARM64 (my MacBook) don't run on Azure's Linux x86 workers. Had to use remote build so Azure compiled the dependencies server-side.

- **Python worker isolation** — Without `PYTHON_ISOLATE_WORKER_DEPENDENCIES=1`, the Azure Functions worker couldn't see the venv packages. One setting, not obvious at all.

- **Retries can cost money** — a trigger retries on an unhandled exception, which is right for a transient Cosmos timeout and wrong for a document that's simply too long. Every retry was another GPT-4o call reaching the same failure, so one bad upload got billed several times. Now failures are sorted into retryable and not, and oversized documents are rejected before any call is made.

- **"Secretless" has to be true end to end** — the first version used managed identity, but only to read keys out of Key Vault. The OpenAI key, Cosmos connection string and storage key all still existed and still sat in Terraform state. Removing them meant role assignments for every hop, disabling key auth on each service, moving off the retiring Y1 plan, and provisioning the Function App with `azapi` because the azurerm Flex resource re-injects a key-based storage setting.

- **Asking the model to count** — the prompt originally requested `word_count` from GPT-4o. It was confidently wrong often enough to notice. Anything deterministic belongs in code, not in a prompt.

---

## What I'd Do Differently / Next

- Deploy from GitHub Actions with OIDC federation (no stored service-principal secret) instead of from the CLI
- Alert on messages landing in the poison queue
- Private endpoints and VNet integration for Storage, Cosmos and OpenAI

---

## Infrastructure

All resources are in `terraform/main.tf`.

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars     # fill in — no secrets in it
cp backend.hcl.example backend.hcl               # one-time state account setup is in this file
terraform init -backend-config=backend.hcl
terraform plan && terraform apply
cd .. && func azure functionapp publish <prefix>-flex --python
```

Things to know up front:

- **The Azure OpenAI account is not provisioned here.** Pass its resource ID and
  endpoint in `terraform.tfvars`; Terraform grants the Function App a role on it.
  Once nothing uses its keys, disable them on the account too:
  `az resource update --ids <openai_resource_id> --set properties.disableLocalAuth=true`
  (skip this while any other app still calls it with a key).
- **`prefix` must be globally unique** — storage and Cosmos names share a
  namespace across all of Azure.
- **State is remote** (Azure Storage, Entra ID auth, versioned). With no secrets
  left in the configuration, the state file no longer holds any.
- **Role assignments take a minute or two to propagate.** If the first apply or
  the first function run returns 403, wait and retry.

---

## Part of a Larger Portfolio

| # | Project | Status |
|---|---------|--------|
| 1 | Serverless LLM Pipeline | ✅ Complete |
| 2 | AI Chatbot on Azure | ✅ Deployed — [live demo](https://woedem24.github.io/azure-ai-chatbot/) |
| 3 | Kubernetes AI Inference (AKS) | 📋 Planned |
| 4 | Multi-Region Architecture | 📋 Planned |

**Woedem Malorku** — AZ-104 · AWS CloudOps Engineer Associate (SOA-C03) · AI-900 · Security+