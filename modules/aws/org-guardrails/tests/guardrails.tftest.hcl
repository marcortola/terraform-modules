# Plan-only tests with a mocked AWS provider; they need no AWS credentials. Policies are
# checked on their decoded JSON.

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "999999999999"
    }
  }

  mock_data "aws_region" {
    defaults = {
      region = "eu-central-1"
    }
  }

  mock_data "aws_organizations_organization" {
    defaults = {
      id          = "o-exampleorg1"
      feature_set = "ALL"
      roots = [{
        arn          = "arn:aws:organizations::999999999999:root/o-exampleorg1/r-ex12"
        id           = "r-ex12"
        name         = "Root"
        policy_types = []
      }]
    }
  }

  mock_data "aws_ssoadmin_instances" {
    defaults = {
      arns = ["arn:aws:sso:::instance/ssoins-0000000000000000"]
    }
  }

  mock_resource "aws_s3_bucket" {
    defaults = {
      arn = "arn:aws:s3:::organization-trail-999999999999"
    }
  }

  mock_resource "aws_ssoadmin_permission_set" {
    defaults = {
      arn = "arn:aws:sso:::permissionSet/ssoins-0000000000000000/ps-0000000000000000"
    }
  }
}

variables {
  iac_account_id = "111111111111"
  iac_bucket_arns = [
    "arn:aws:s3:::alpha-tfstate-111111111111",
    "arn:aws:s3:::inventory-111111111111",
    "arn:aws:s3:::org-state-111111111111",
  ]
}

run "trail_records_the_organisation_and_iac_bucket_data_events" {
  command = plan

  assert {
    condition     = aws_cloudtrail.organization.is_organization_trail && aws_cloudtrail.organization.is_multi_region_trail && aws_cloudtrail.organization.enable_log_file_validation
    error_message = "The trail must be a multi-Region organization trail with log file validation."
  }

  assert {
    condition = anytrue([
      for selector in aws_cloudtrail.organization.advanced_event_selector :
      length(selector.field_selector) == 1 && one([for field in selector.field_selector : field.equals if field.field == "eventCategory"]) == tolist(["Management"])
    ])
    error_message = "The trail must record all management events, read and write."
  }

  assert {
    condition = toset(flatten([
      for selector in aws_cloudtrail.organization.advanced_event_selector : [
        for field in selector.field_selector : field.starts_with if field.field == "resources.ARN"
      ]
      ])) == toset([
      "arn:aws:s3:::alpha-tfstate-111111111111/",
      "arn:aws:s3:::inventory-111111111111/",
      "arn:aws:s3:::org-state-111111111111/",
    ])
    error_message = "The trail must record S3 data events on exactly the iac buckets' objects."
  }

  assert {
    condition     = aws_s3_bucket.trail.bucket == "organization-trail-999999999999"
    error_message = "The log bucket must be named after the management account."
  }

  assert {
    condition = (
      one([for rule in aws_s3_bucket_lifecycle_configuration.trail.rule : rule.expiration[0].days if rule.id == "expire-logs"]) == 365
      && one([for rule in aws_s3_bucket_lifecycle_configuration.trail.rule : rule.abort_incomplete_multipart_upload[0].days_after_initiation if rule.id == "abort-incomplete-multipart-uploads"]) == 7
    )
    error_message = "Trail logs must expire after 365 days and incomplete uploads after 7."
  }

  assert {
    condition     = aws_s3_bucket_versioning.trail.versioning_configuration[0].status == "Enabled" && one(one(aws_s3_bucket_server_side_encryption_configuration.trail.rule).apply_server_side_encryption_by_default).sse_algorithm == "AES256"
    error_message = "The log bucket must be versioned and use SSE-S3."
  }

  assert {
    condition = one([
      for statement in jsondecode(aws_s3_bucket_policy.trail.policy).Statement : statement.Resource
      if statement.Sid == "AWSCloudTrailWrite"
      ]) == [
      "arn:aws:s3:::organization-trail-999999999999/AWSLogs/999999999999/*",
      "arn:aws:s3:::organization-trail-999999999999/AWSLogs/o-exampleorg1/*",
    ]
    error_message = "CloudTrail must write only the management account's and the organisation's log paths."
  }
}

run "scps_deny_leaving_and_protect_exactly_the_input_buckets" {
  command = plan

  assert {
    condition     = jsondecode(aws_organizations_policy.deny_leave.content).Statement[0].Action == "organizations:LeaveOrganization" && aws_organizations_policy_attachment.deny_leave.target_id == "r-ex12"
    error_message = "The organisation root must carry the LeaveOrganization deny."
  }

  assert {
    condition     = aws_organizations_policy_attachment.iac_guardrails.target_id == "111111111111"
    error_message = "The guardrail SCP must be attached to the iac account."
  }

  assert {
    condition = one([
      for statement in jsondecode(aws_organizations_policy.iac_guardrails.content).Statement : statement.Resource
      if statement.Sid == "ProtectStateBuckets"
      ]) == [
      "arn:aws:s3:::alpha-tfstate-111111111111",
      "arn:aws:s3:::inventory-111111111111",
      "arn:aws:s3:::org-state-111111111111",
    ]
    error_message = "The bucket deny must list exactly the input bucket ARNs."
  }

  assert {
    condition = one([
      for statement in jsondecode(aws_organizations_policy.iac_guardrails.content).Statement : statement.Resource
      if statement.Sid == "ProtectStateObjectVersions"
      ]) == [
      "arn:aws:s3:::alpha-tfstate-111111111111/*",
      "arn:aws:s3:::inventory-111111111111/*",
      "arn:aws:s3:::org-state-111111111111/*",
    ]
    error_message = "The object-version deny must list exactly the input buckets' objects."
  }

  assert {
    condition = toset(flatten([
      for statement in jsondecode(aws_organizations_policy.iac_guardrails.content).Statement : statement.Action
      ])) == toset([
      "s3:DeleteBucket", "s3:PutBucketVersioning", "s3:DeleteObjectVersion",
      "kms:ScheduleKeyDeletion", "kms:DisableKey", "kms:DeleteAlias",
      "cloudtrail:DeleteTrail", "cloudtrail:StopLogging", "cloudtrail:UpdateTrail", "cloudtrail:PutEventSelectors",
    ])
    error_message = "The guardrail SCP must deny exactly the bucket, key and trail actions."
  }

  assert {
    condition = alltrue([
      for statement in jsondecode(aws_organizations_policy.iac_guardrails.content).Statement :
      statement.Effect == "Deny" && !can(statement.Condition)
    ])
    error_message = "The guardrail SCP must only deny, with no exception principal."
  }
}

run "read_permission_set_carries_explicit_denies" {
  command = plan

  assert {
    condition     = aws_ssoadmin_permission_set.read.name == "iac-read" && aws_ssoadmin_managed_policy_attachment.read_view_only.managed_policy_arn == "arn:aws:iam::aws:policy/job-function/ViewOnlyAccess"
    error_message = "iac-read must be ViewOnlyAccess plus its inline policy."
  }

  assert {
    condition = one([
      for statement in jsondecode(aws_ssoadmin_permission_set_inline_policy.read.inline_policy).Statement : statement
      if statement.Sid == "DenySecretValues"
    ]) == { Sid = "DenySecretValues", Effect = "Deny", Action = ["ssm:GetParameter*", "kms:Decrypt"], Resource = "*" }
    error_message = "iac-read must be denied every parameter value and every decrypt."
  }

  assert {
    condition = one([
      for statement in jsondecode(aws_ssoadmin_permission_set_inline_policy.read.inline_policy).Statement : statement
      if statement.Sid == "DenyStateObjects"
      ]) == {
      Sid    = "DenyStateObjects"
      Effect = "Deny"
      Action = "s3:GetObject*"
      Resource = [
        "arn:aws:s3:::alpha-tfstate-111111111111/*",
        "arn:aws:s3:::inventory-111111111111/*",
        "arn:aws:s3:::org-state-111111111111/*",
      ]
    }
    error_message = "iac-read must be denied every object of the state, inventory and org-state buckets."
  }

  assert {
    condition = one([
      for statement in jsondecode(aws_ssoadmin_permission_set_inline_policy.read.inline_policy).Statement : statement.Resource
      if statement.Effect == "Allow" && statement.Action == "s3:GetObject"
    ]) == "arn:aws:s3:::organization-trail-999999999999/*"
    error_message = "iac-read may read objects of the trail log bucket only."
  }

  assert {
    condition = alltrue(flatten([
      for statement in jsondecode(aws_ssoadmin_permission_set_inline_policy.read.inline_policy).Statement : [
        for action in flatten([statement.Action]) : can(regex("^[a-z0-9]+:(List|Describe|Get)", action))
      ] if statement.Effect == "Allow"
    ]))
    error_message = "iac-read may only be granted List, Describe and Get actions."
  }

  assert {
    condition     = aws_ssoadmin_permission_set.read.session_duration == "PT12H"
    error_message = "iac-read sessions must last 12 hours."
  }
}

run "refuses_organisation_without_all_features" {
  command = plan

  override_data {
    target = data.aws_organizations_organization.organization
    values = {
      id          = "o-exampleorg1"
      feature_set = "CONSOLIDATED_BILLING"
      roots       = []
    }
  }

  expect_failures = [data.aws_organizations_organization.organization]
}

run "refuses_region_without_identity_center" {
  command = plan

  override_data {
    target = data.aws_ssoadmin_instances.identity_center
    values = {
      arns               = []
      identity_store_ids = []
    }
  }

  expect_failures = [data.aws_ssoadmin_instances.identity_center]
}

run "rejects_wildcard_bucket_arn" {
  command = plan

  variables {
    iac_bucket_arns = ["arn:aws:s3:::*-tfstate-111111111111"]
  }

  expect_failures = [var.iac_bucket_arns]
}

run "rejects_object_arn" {
  command = plan

  variables {
    iac_bucket_arns = ["arn:aws:s3:::alpha-tfstate-111111111111/*"]
  }

  expect_failures = [var.iac_bucket_arns]
}

run "rejects_malformed_account_id" {
  command = plan

  variables {
    iac_account_id = "11111111111"
  }

  expect_failures = [var.iac_account_id]
}
