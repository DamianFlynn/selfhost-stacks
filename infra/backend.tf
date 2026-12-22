# Remote state: Azure Blob, in the operator's Visual Studio Enterprise subscription
# (tenant diginerve.net), resource group rg-selfhost-tfstate-neu.
#
# Why remote: until 2026-12-20 the state was a local file copied between workstations, with no
# locking, so two machines could each hold "the" state. Blob storage gives one copy, a lease lock
# during plan/apply, and blob versioning (30-day soft delete) for rollback.
#
# Why this is safe to publish: the block names an account and a container, nothing more. The
# account has shared-key access DISABLED and no public blob access; the only way in is an Entra
# identity holding Storage Blob Data Contributor on it. The state itself still contains the LXC
# root passwords in cleartext and must never be copied back into this PUBLIC repo.
#
# How to authenticate: the Azure CLI login for that tenant. On the operator's workstations:
#   export AZURE_CONFIG_DIR=~/.azure-contexts/diginerve.net
# before `terraform init` / `plan`. Without it the backend fails closed with an auth error.
terraform {
  backend "azurerm" {
    storage_account_name = "stselfhosttfstateneu01"
    container_name       = "selfhost-tfstate"
    key                  = "proxmox/atlantis.tfstate"
    use_azuread_auth     = true
  }
}
