variable "infrastructure_repositories" {
  description = "Infrastructure repositories, keyed by a short name that prefixes their role names (<key>-tofu-plan, <key>-tofu-apply). project is a key of var.projects. subject_prefix is the repository's immutable subject prefix, repo:OWNER@OWNER-ID/REPO@REPO-ID. apply_subject is the exact customised sub of the apply workflow dispatched on main, read from a real token (docs/state-backend.md)."
  type = map(object({
    project        = string
    subject_prefix = string
    apply_subject  = string
  }))

  validation {
    condition     = alltrue([for key in keys(var.infrastructure_repositories) : can(regex("^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$", key))])
    error_message = "Repository keys must be 1-40 lower-case letters, digits or hyphens, starting and ending with a letter or digit; they prefix IAM role names."
  }

  validation {
    condition     = alltrue([for repository in var.infrastructure_repositories : can(regex("^repo:[A-Za-z0-9-]+@[0-9]+/[A-Za-z0-9._-]+@[0-9]+$", repository.subject_prefix))])
    error_message = "subject_prefix must be the immutable form repo:OWNER@OWNER-ID/REPO@REPO-ID."
  }

  validation {
    condition = alltrue([
      for repository in var.infrastructure_repositories :
      startswith(repository.apply_subject, "${repository.subject_prefix}:ref:refs/heads/main:") && !can(regex("[*?]", repository.apply_subject))
    ])
    error_message = "apply_subject must be one exact subject of the repository's main branch, starting with \"<subject_prefix>:ref:refs/heads/main:\", without wildcards."
  }
}

variable "projects" {
  description = "aws/iac-backend's projects output: each project's state bucket and key ARNs."
  type = map(object({
    state_bucket_arn = string
    state_key_arn    = string
  }))

  validation {
    condition     = alltrue([for repository in var.infrastructure_repositories : contains(keys(var.projects), repository.project)])
    error_message = "Every infrastructure repository's project must be a key of projects."
  }
}

variable "inventory_bucket_arn" {
  description = "aws/iac-backend's inventory_bucket_arn output"
  type        = string
}

variable "org_state_bucket_arn" {
  description = "aws/iac-backend's org_state_bucket_arn output; every apply role is explicitly denied it"
  type        = string
}

# Kept apart from infrastructure_repositories: the roles' trust depends only on that
# variable, so a workload role whose trust names a plan or apply role can be passed here
# without a dependency cycle.
variable "workload_role_arns" {
  description = "Roles in workload accounts that each infrastructure repository's roles may assume, keyed as infrastructure_repositories: plan lists the read roles its plan role assumes, apply the roles its apply role assumes."
  type = map(object({
    plan  = optional(list(string), [])
    apply = optional(list(string), [])
  }))
  default = {}

  validation {
    condition     = alltrue([for key in keys(var.workload_role_arns) : contains(keys(var.infrastructure_repositories), key)])
    error_message = "Every workload_role_arns key must be a key of infrastructure_repositories."
  }

  validation {
    condition = alltrue(flatten([
      for roles in var.workload_role_arns : [
        for arn in concat(roles.plan, roles.apply) : can(regex("^arn:aws:iam::[0-9]{12}:role/[A-Za-z0-9+=,.@_/-]+$", arn))
      ]
    ]))
    error_message = "workload_role_arns must be IAM role ARNs without wildcards."
  }
}

variable "app_repositories" {
  description = "App repositories that read one inventory object, keyed by a short name that prefixes the role name (<key>-inventory-reader). subject_prefix is the immutable subject prefix; environments are the deploy environments whose jobs read the object; inventory_object_key is <project>/<root>.json."
  type = map(object({
    subject_prefix       = string
    environments         = list(string)
    inventory_object_key = string
  }))
  default = {}

  validation {
    condition     = alltrue([for key in keys(var.app_repositories) : can(regex("^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$", key))])
    error_message = "Repository keys must be 1-40 lower-case letters, digits or hyphens, starting and ending with a letter or digit; they prefix IAM role names."
  }

  validation {
    condition     = alltrue([for repository in var.app_repositories : can(regex("^repo:[A-Za-z0-9-]+@[0-9]+/[A-Za-z0-9._-]+@[0-9]+$", repository.subject_prefix))])
    error_message = "subject_prefix must be the immutable form repo:OWNER@OWNER-ID/REPO@REPO-ID."
  }

  validation {
    condition = alltrue([
      for repository in var.app_repositories :
      length(repository.environments) > 0 && alltrue([for environment in repository.environments : can(regex("^[^*?:]+$", environment))])
    ])
    error_message = "Each app repository needs at least one environment, and environment names cannot contain *, ? or :."
  }

  validation {
    condition     = alltrue([for repository in var.app_repositories : can(regex("^[a-z0-9][a-z0-9-]*/[A-Za-z0-9._-]+\\.json$", repository.inventory_object_key))])
    error_message = "inventory_object_key must be one object, <project>/<root>.json, without wildcards."
  }
}
