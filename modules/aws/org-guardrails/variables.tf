variable "iac_account_id" {
  description = "ID of the organisation's iac member account, which the guardrail SCP is attached to"
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.iac_account_id))
    error_message = "iac_account_id must be a 12-digit AWS account ID."
  }
}

variable "iac_bucket_arns" {
  description = "ARNs of the iac account's state, inventory and org-state buckets: aws/iac-backend's guarded_bucket_arns output, so the SCP waits for the buckets' versioning. The SCP protects, the trail records and iac-read may not read exactly these."
  type        = list(string)

  validation {
    condition     = length(var.iac_bucket_arns) > 0
    error_message = "iac_bucket_arns must list at least one bucket."
  }

  validation {
    condition     = alltrue([for arn in var.iac_bucket_arns : can(regex("^arn:aws:s3:::[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", arn))])
    error_message = "iac_bucket_arns must be bucket ARNs, without wildcards or object paths."
  }
}

variable "read_permission_set_name" {
  description = "Name of the read-only IAM Identity Center permission set this module creates"
  type        = string
  default     = "iac-read"
}
