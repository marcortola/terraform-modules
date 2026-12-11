# The deploy variables pattern of docs/state-backend.md: the root writes the values a deploy
# reads as GitHub Actions environment variables, KNOWN_HOSTS from committed host keys.
terraform {
  required_providers {
    github = {
      source  = "integrations/github"
      version = "~> 6.13"
    }
  }
}

# The token comes from GITHUB_TOKEN: tofu-local maps it and keeps the provider from falling
# back to the gh login.
provider "github" {
  owner = var.github_owner
}

variable "github_owner" {
  description = "Owner of the deploying repository"
  type        = string
}

variable "repository" {
  description = "Deploying repository, without the owner"
  type        = string
}

variable "environment" {
  description = "GitHub environment the deploy job runs in"
  type        = string
}

# Stands in for the server modules' address outputs.
variable "web_server_ips" {
  description = "Addresses the deploy reaches"
  type        = list(string)
}

locals {
  # Committed host public keys, one list entry per key type: `ssh-keyscan -p 937 <address>`
  # from a trusted network after the server's first boot, checked against its console.
  host_public_keys = {
    "192.0.2.10" = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFixtureHostKeyOnlyNotARealKeyAAAAAAAAAAAAA",
      "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYFixtureHostKeyOnlyNotARealKeyCCC",
    ]
    "192.0.2.11" = ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFixtureHostKeyOnlyNotARealKeyBBBBBBBBBBBBB"]
  }

  deploy_variables = {
    WEB_SERVER_IPS = join(",", var.web_server_ips)
    KNOWN_HOSTS = join("\n", flatten([
      for ip in var.web_server_ips : [for key in lookup(local.host_public_keys, ip, []) : "[${ip}]:937 ${key}"]
    ]))
  }
}

resource "github_actions_environment_variable" "deploy" {
  for_each = local.deploy_variables

  repository    = var.repository
  environment   = var.environment
  variable_name = each.key
  value         = each.value

  lifecycle {
    precondition {
      condition     = alltrue([for ip in var.web_server_ips : length(lookup(local.host_public_keys, ip, [])) > 0])
      error_message = "Every address in web_server_ips needs its host public keys in local.host_public_keys."
    }
  }
}

# Deploy variables set by hand before this root owned them are imported, not recreated. The
# list is a variable because tofu test cannot plan an import against a mocked provider
# (OpenTofu 1.13.11 crashes: "Importing is not supported in testing context"), so every test
# file sets it to []. Delete the import block, this variable and the tests' setting of it once the
# import has been applied.
variable "imported_variables" {
  description = "Names of existing deploy variables to import into github_actions_environment_variable.deploy"
  type        = set(string)
  default     = ["WEB_SERVER_IPS"]
}

import {
  for_each = var.imported_variables
  to       = github_actions_environment_variable.deploy[each.key]
  id       = "${var.repository}:${var.environment}:${each.key}"
}
