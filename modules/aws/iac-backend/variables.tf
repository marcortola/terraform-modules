variable "projects" {
  description = "Projects whose OpenTofu state this account holds, keyed by project name. Each gets a state bucket <project>-tfstate-<account id> and a KMS key alias/<project>-tfstate. key_user_role_arns are the project's plan and apply role ARNs (aws/github-oidc's plan_role_arns and apply_role_arns), the only roles that may use the key."
  type = map(object({
    key_user_role_arns = list(string)
  }))

  # Bucket names are at most 63 characters: <project> + "-tfstate-" + a 12-digit account ID.
  validation {
    condition = alltrue([
      for project in keys(var.projects) : can(regex("^[a-z0-9]([a-z0-9-]{0,40}[a-z0-9])?$", project))
    ])
    error_message = "Project names must be 1-42 lower-case letters, digits or hyphens, starting and ending with a letter or digit."
  }

  validation {
    condition     = alltrue([for project in var.projects : length(project.key_user_role_arns) > 0])
    error_message = "Each project needs at least one key user role, or no CI role could read its state."
  }

  validation {
    condition = alltrue(flatten([
      for project in var.projects : [
        for arn in project.key_user_role_arns : can(regex("^arn:aws:iam::[0-9]{12}:role/[A-Za-z0-9+=,.@_/-]+$", arn))
      ]
    ]))
    error_message = "key_user_role_arns must be IAM role ARNs without wildcards."
  }
}

variable "admin_role_name_pattern" {
  description = "Role name pattern, after role/, of the administrator permission set's roles in this account. Only those roles may use the org-state key and write the org-state bucket, besides the project roles' key use. The path's Region segment, * or a Region name, is required: IAM Identity Center adds it in every Region but us-east-1, and docs/state-backend.md enables it in eu-central-1."
  type        = string
  default     = "aws-reserved/sso.amazonaws.com/*/AWSReservedSSO_iac-admin_*"

  # One literal permission set name: a wildcard there would match other permission sets' roles.
  validation {
    condition     = can(regex("^aws-reserved/sso\\.amazonaws\\.com/(\\*|[a-z]{2}(-[a-z]+)+-[0-9])/AWSReservedSSO_[A-Za-z0-9_+=,.@-]{1,32}_\\*$", var.admin_role_name_pattern))
    error_message = "admin_role_name_pattern must be aws-reserved/sso.amazonaws.com/<* or Region>/AWSReservedSSO_<permission set>_*, with a literal permission set name."
  }
}
