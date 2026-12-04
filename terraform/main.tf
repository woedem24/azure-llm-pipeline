terraform {
  required_version = ">= 1.5.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
    azapi = {
      source  = "Azure/azapi"
      version = "~> 2.0"
    }
  }

  # Remote state, authenticated with Entra ID (no storage key). Values come
  # from backend.hcl — see backend.hcl.example and the README. Run
  # `terraform init -backend-config=backend.hcl`.
  backend "azurerm" {
    use_azuread_auth = true
  }
}

provider "azurerm" {
  subscription_id = var.subscription_id
  # Shared-key access is disabled on the storage account below, so the
  # provider has to use Entra ID for any data-plane call it makes.
  storage_use_azuread = true
  features {}
}

provider "azapi" {
  subscription_id = var.subscription_id
}

# ─────────────────────────────────────────────────────────
# Variables
# ─────────────────────────────────────────────────────────
variable "subscription_id" {
  description = "Azure subscription ID (required by the azurerm v4 provider)"
  type        = string
}

variable "location" {
  description = "Azure region for all resources"
  type        = string
  default     = "eastus2"
}

variable "prefix" {
  description = <<-EOT
    Name prefix for every resource.

    Storage account and Cosmos DB names share a GLOBAL namespace, so this
    must be unique across all of Azure. Set your own in terraform.tfvars.
  EOT
  type        = string
  default     = "llmpipeline"

  validation {
    condition     = can(regex("^[a-z0-9]{3,17}$", var.prefix))
    error_message = "prefix must be 3-17 lowercase alphanumeric characters (storage account names allow no dashes and cap at 24)."
  }
}

variable "openai_resource_id" {
  description = <<-EOT
    Resource ID of the existing Azure OpenAI account. The Function App's
    managed identity is granted "Cognitive Services OpenAI User" on it.
    Find it with:
      az cognitiveservices account show -n <name> -g <rg> --query id -o tsv
  EOT
  type        = string

  validation {
    condition     = can(regex("^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft.CognitiveServices/accounts/[^/]+$", var.openai_resource_id))
    error_message = "openai_resource_id must be a full Microsoft.CognitiveServices/accounts resource ID."
  }
}

variable "openai_endpoint" {
  description = "Azure OpenAI endpoint URL, e.g. https://<name>.openai.azure.com/ (not a secret)"
  type        = string
}

variable "openai_deployment" {
  description = "Name of the GPT-4o deployment on the OpenAI account"
  type        = string
  default     = "gpt-4o"
}

variable "maximum_instance_count" {
  description = "Flex Consumption scale-out ceiling. Each instance can call OpenAI, so this is also a spend control."
  type        = number
  default     = 10

  validation {
    condition     = var.maximum_instance_count >= 1 && var.maximum_instance_count <= 1000
    error_message = "maximum_instance_count must be between 1 and 1000."
  }
}

variable "grant_deployer_data_access" {
  description = <<-EOT
    Grant the identity running Terraform data-plane access to the storage
    account and Cosmos DB. Needed for local development (DefaultAzureCredential
    falls back to your az login), for uploading test documents with
    `az storage blob upload --auth-mode login`, and for the provider itself,
    because shared-key access is disabled.
  EOT
  type        = bool
  default     = true
}

locals {
  tags = {
    project     = var.prefix
    environment = "demo"
    managed_by  = "terraform"
  }

  input_container      = "input-documents"
  deployment_container = "app-package"
  event_queue          = "document-events"
}

data "azurerm_client_config" "current" {}

resource "azurerm_resource_group" "rg" {
  name     = "${var.prefix}-rg"
  location = var.location
  tags     = local.tags
}

# ─────────────────────────────────────────────────────────
# Storage — input documents, the event queue, and the app package.
# Shared-key access is OFF: every client, including the Functions host,
# authenticates with Entra ID.
# ─────────────────────────────────────────────────────────
resource "azurerm_storage_account" "sa" {
  name                     = "${var.prefix}sa"
  resource_group_name      = azurerm_resource_group.rg.name
  location                 = azurerm_resource_group.rg.location
  account_tier             = "Standard"
  account_replication_type = "LRS"
  min_tls_version          = "TLS1_2"

  shared_access_key_enabled       = false
  default_to_oauth_authentication = true
  allow_nested_items_to_be_public = false

  blob_properties {
    delete_retention_policy {
      days = 7
    }
    container_delete_retention_policy {
      days = 7
    }
  }

  tags = local.tags
}

resource "azurerm_storage_container" "input" {
  name                  = local.input_container
  storage_account_id    = azurerm_storage_account.sa.id
  container_access_type = "private"
}

resource "azurerm_storage_container" "deployment" {
  name                  = local.deployment_container
  storage_account_id    = azurerm_storage_account.sa.id
  container_access_type = "private"
}

resource "azurerm_storage_queue" "events" {
  name               = local.event_queue
  storage_account_id = azurerm_storage_account.sa.id
}

# ─────────────────────────────────────────────────────────
# Event routing: BlobCreated in input-documents -> storage queue.
#
# Flex Consumption only supports event-based blob triggers, and the direct
# Event Grid -> Function webhook authenticates with a function system key.
# Routing through a queue keeps the whole path keyless (Event Grid delivers
# with its own managed identity) and adds buffering plus a poison queue
# for documents that keep failing.
# ─────────────────────────────────────────────────────────
resource "azurerm_eventgrid_system_topic" "storage" {
  name                = "${var.prefix}-storage-events"
  resource_group_name = azurerm_resource_group.rg.name
  location            = azurerm_resource_group.rg.location
  source_resource_id  = azurerm_storage_account.sa.id
  topic_type          = "Microsoft.Storage.StorageAccounts"

  identity {
    type = "SystemAssigned"
  }

  tags = local.tags
}

resource "azurerm_role_assignment" "eventgrid_queue_sender" {
  scope                = azurerm_storage_account.sa.id
  role_definition_name = "Storage Queue Data Message Sender"
  principal_id         = azurerm_eventgrid_system_topic.storage.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_eventgrid_system_topic_event_subscription" "blob_created" {
  name                = "input-documents-created"
  system_topic        = azurerm_eventgrid_system_topic.storage.name
  resource_group_name = azurerm_resource_group.rg.name

  included_event_types = ["Microsoft.Storage.BlobCreated"]

  subject_filter {
    subject_begins_with = "/blobServices/default/containers/${local.input_container}/blobs/"
  }

  delivery_identity {
    type = "SystemAssigned"
  }

  storage_queue_endpoint {
    storage_account_id = azurerm_storage_account.sa.id
    queue_name         = azurerm_storage_queue.events.name
  }

  depends_on = [azurerm_role_assignment.eventgrid_queue_sender]
}

# ─────────────────────────────────────────────────────────
# Monitoring — local (key-based) ingestion disabled; the function writes
# telemetry with its managed identity.
# ─────────────────────────────────────────────────────────
resource "azurerm_log_analytics_workspace" "law" {
  name                = "${var.prefix}-law"
  resource_group_name = azurerm_resource_group.rg.name
  location            = azurerm_resource_group.rg.location
  sku                 = "PerGB2018"
  retention_in_days   = 30
  tags                = local.tags
}

resource "azurerm_application_insights" "ai" {
  name                         = "${var.prefix}-insights"
  resource_group_name          = azurerm_resource_group.rg.name
  location                     = azurerm_resource_group.rg.location
  workspace_id                 = azurerm_log_analytics_workspace.law.id
  application_type             = "web"
  local_authentication_enabled = false
  tags                         = local.tags
}

# ─────────────────────────────────────────────────────────
# Function App — Flex Consumption (FC1)
#
# Provisioned with azapi rather than azurerm_function_app_flex_consumption:
# the azurerm resource injects a key-based AzureWebJobsStorage setting even
# when identity-based storage is selected (open provider issues #29149,
# #30732, #33211). azapi sets exactly what is declared here. This is the
# same approach as Microsoft's Flex Consumption Terraform samples.
# ─────────────────────────────────────────────────────────
resource "azurerm_service_plan" "flex" {
  name                = "${var.prefix}-flex-plan"
  resource_group_name = azurerm_resource_group.rg.name
  location            = azurerm_resource_group.rg.location
  os_type             = "Linux"
  sku_name            = "FC1"
  tags                = local.tags
}

resource "azapi_resource" "func" {
  type      = "Microsoft.Web/sites@2024-04-01"
  name      = "${var.prefix}-flex"
  parent_id = azurerm_resource_group.rg.id
  location  = azurerm_resource_group.rg.location
  tags      = local.tags

  # The 2024-04-01 schema shipped with azapi predates some Flex properties.
  schema_validation_enabled = false

  identity {
    type = "SystemAssigned"
  }

  body = {
    kind = "functionapp,linux"
    properties = {
      serverFarmId = azurerm_service_plan.flex.id
      httpsOnly    = true

      functionAppConfig = {
        deployment = {
          storage = {
            type  = "blobContainer"
            value = "${azurerm_storage_account.sa.primary_blob_endpoint}${azurerm_storage_container.deployment.name}"
            authentication = {
              type = "SystemAssignedIdentity"
            }
          }
        }
        scaleAndConcurrency = {
          maximumInstanceCount = var.maximum_instance_count
          instanceMemoryMB     = 2048
        }
        runtime = {
          name    = "python"
          version = "3.12"
        }
      }

      siteConfig = {
        minTlsVersion = "1.2"
        ftpsState     = "Disabled"
        appSettings = [
          # Identity-based host storage: no connection string, no key.
          { name = "AzureWebJobsStorage__accountName", value = azurerm_storage_account.sa.name },
          { name = "APPLICATIONINSIGHTS_CONNECTION_STRING", value = azurerm_application_insights.ai.connection_string },
          { name = "APPLICATIONINSIGHTS_AUTHENTICATION_STRING", value = "Authorization=AAD" },
          { name = "AZURE_OPENAI_ENDPOINT", value = var.openai_endpoint },
          { name = "AZURE_OPENAI_DEPLOYMENT", value = var.openai_deployment },
          { name = "COSMOS_ENDPOINT", value = azurerm_cosmosdb_account.cosmos.endpoint },
          { name = "COSMOS_DATABASE", value = azurerm_cosmosdb_sql_database.db.name },
          { name = "COSMOS_CONTAINER", value = azurerm_cosmosdb_sql_container.container.name },
        ]
      }
    }
  }

  response_export_values = ["properties.defaultHostName"]
}

locals {
  func_principal_id = azapi_resource.func.identity[0].principal_id
}

# ─────────────────────────────────────────────────────────
# Role assignments — the Function App's managed identity
# Each grants the narrowest built-in role that covers what the code does.
# ─────────────────────────────────────────────────────────
resource "azurerm_role_assignment" "func_blob" {
  # Host storage (leases, app package) and reading input documents.
  scope                = azurerm_storage_account.sa.id
  role_definition_name = "Storage Blob Data Owner"
  principal_id         = local.func_principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "func_queue" {
  # Queue trigger: read, delete, and move failures to the poison queue.
  scope                = azurerm_storage_account.sa.id
  role_definition_name = "Storage Queue Data Contributor"
  principal_id         = local.func_principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "func_openai" {
  scope                = var.openai_resource_id
  role_definition_name = "Cognitive Services OpenAI User"
  principal_id         = local.func_principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "func_monitoring" {
  scope                = azurerm_application_insights.ai.id
  role_definition_name = "Monitoring Metrics Publisher"
  principal_id         = local.func_principal_id
  principal_type       = "ServicePrincipal"
}

# Cosmos DB data-plane RBAC is separate from Azure RBAC: it uses SQL role
# definitions on the account. ...0002 is the built-in Data Contributor.
resource "azurerm_cosmosdb_sql_role_assignment" "func" {
  resource_group_name = azurerm_resource_group.rg.name
  account_name        = azurerm_cosmosdb_account.cosmos.name
  role_definition_id  = "${azurerm_cosmosdb_account.cosmos.id}/sqlRoleDefinitions/00000000-0000-0000-0000-000000000002"
  principal_id        = local.func_principal_id
  scope               = azurerm_cosmosdb_account.cosmos.id
}

# ─────────────────────────────────────────────────────────
# Role assignments — the person running Terraform (optional)
# ─────────────────────────────────────────────────────────
resource "azurerm_role_assignment" "deployer_blob" {
  count                = var.grant_deployer_data_access ? 1 : 0
  scope                = azurerm_storage_account.sa.id
  role_definition_name = "Storage Blob Data Owner"
  principal_id         = data.azurerm_client_config.current.object_id
}

resource "azurerm_role_assignment" "deployer_queue" {
  count                = var.grant_deployer_data_access ? 1 : 0
  scope                = azurerm_storage_account.sa.id
  role_definition_name = "Storage Queue Data Contributor"
  principal_id         = data.azurerm_client_config.current.object_id
}

resource "azurerm_cosmosdb_sql_role_assignment" "deployer" {
  count               = var.grant_deployer_data_access ? 1 : 0
  resource_group_name = azurerm_resource_group.rg.name
  account_name        = azurerm_cosmosdb_account.cosmos.name
  role_definition_id  = "${azurerm_cosmosdb_account.cosmos.id}/sqlRoleDefinitions/00000000-0000-0000-0000-000000000002"
  principal_id        = data.azurerm_client_config.current.object_id
  scope               = azurerm_cosmosdb_account.cosmos.id
}

# ─────────────────────────────────────────────────────────
# Cosmos DB — key-based auth disabled; Entra ID only.
# ─────────────────────────────────────────────────────────
resource "azurerm_cosmosdb_account" "cosmos" {
  name                = "${var.prefix}-cosmos"
  resource_group_name = azurerm_resource_group.rg.name
  location            = azurerm_resource_group.rg.location
  offer_type          = "Standard"
  kind                = "GlobalDocumentDB"

  local_authentication_enabled = false
  # Account keys can't change account metadata (databases, containers).
  access_key_metadata_writes_enabled = false

  capabilities {
    name = "EnableServerless"
  }

  consistency_policy {
    consistency_level = "Session"
  }

  geo_location {
    location          = azurerm_resource_group.rg.location
    failover_priority = 0
  }

  tags = local.tags
}

resource "azurerm_cosmosdb_sql_database" "db" {
  name                = "pipeline-db"
  resource_group_name = azurerm_resource_group.rg.name
  account_name        = azurerm_cosmosdb_account.cosmos.name
}

resource "azurerm_cosmosdb_sql_container" "container" {
  name                = "processed-documents"
  resource_group_name = azurerm_resource_group.rg.name
  account_name        = azurerm_cosmosdb_account.cosmos.name
  database_name       = azurerm_cosmosdb_sql_database.db.name
  partition_key_paths = ["/partitionKey"]

  # Expire analysis results after 90 days rather than accumulating forever.
  default_ttl = 7776000
}

# ─────────────────────────────────────────────────────────
# Outputs
# ─────────────────────────────────────────────────────────
output "function_app_name" {
  value = azapi_resource.func.name
}

output "function_app_hostname" {
  value = azapi_resource.func.output.properties.defaultHostName
}

output "storage_account_name" {
  value = azurerm_storage_account.sa.name
}

output "cosmos_endpoint" {
  value = azurerm_cosmosdb_account.cosmos.endpoint
}
