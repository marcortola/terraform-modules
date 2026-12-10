# Plan-only tests with a mocked AWS provider; they need no AWS credentials.

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "111111111111"
    }
  }
}

variables {
  projects = {
    alpha = {
      key_user_role_arns = [
        "arn:aws:iam::111111111111:role/alpha-infrastructure-tofu-plan",
        "arn:aws:iam::111111111111:role/alpha-infrastructure-tofu-apply",
      ]
    }
    beta = {
      key_user_role_arns = ["arn:aws:iam::111111111111:role/beta-infrastructure-tofu-apply"]
    }
  }
}

run "buckets_are_named_by_project_and_account" {
  command = plan

  assert {
    condition = sort([for bucket in aws_s3_bucket.buckets : bucket.bucket]) == tolist([
      "alpha-tfstate-111111111111",
      "beta-tfstate-111111111111",
      "inventory-111111111111",
      "org-state-111111111111",
    ])
    error_message = "Expected one state bucket per project, one inventory bucket and one org-state bucket, each suffixed with the account ID."
  }

  assert {
    condition     = sort([for alias in aws_kms_alias.key_aliases : alias.name]) == tolist(["alias/alpha-tfstate", "alias/beta-tfstate", "alias/org-state"])
    error_message = "Expected one key alias per project and alias/org-state."
  }

  assert {
    condition     = alltrue([for versioning in aws_s3_bucket_versioning.buckets : versioning.versioning_configuration[0].status == "Enabled"])
    error_message = "Every bucket must have versioning on."
  }

  assert {
    condition     = alltrue([for controls in aws_s3_bucket_ownership_controls.buckets : controls.rule[0].object_ownership == "BucketOwnerEnforced"])
    error_message = "Every bucket must disable ACLs with BucketOwnerEnforced."
  }

  assert {
    condition = alltrue([
      for block in aws_s3_bucket_public_access_block.buckets :
      block.block_public_acls && block.block_public_policy && block.ignore_public_acls && block.restrict_public_buckets
    ])
    error_message = "Every bucket must block all public access."
  }

  assert {
    condition     = output.guarded_bucket_arns == sort([for bucket in aws_s3_bucket.buckets : bucket.arn])
    error_message = "guarded_bucket_arns must list every state, inventory and org-state bucket."
  }

  assert {
    condition     = keys(output.projects) == ["alpha", "beta"] && output.projects["alpha"].state_bucket_name == "alpha-tfstate-111111111111"
    error_message = "The projects output must carry each project's state bucket."
  }
}

run "lifecycle_expires_noncurrent_versions_and_uploads" {
  command = plan

  assert {
    condition = alltrue([
      for key in ["alpha-tfstate", "beta-tfstate", "org-state"] :
      one([for rule in aws_s3_bucket_lifecycle_configuration.buckets[key].rule : rule.noncurrent_version_expiration[0].noncurrent_days if rule.id == "expire-noncurrent-versions"]) == 90
    ])
    error_message = "State and org-state noncurrent versions must expire after 90 days."
  }

  assert {
    condition     = one([for rule in aws_s3_bucket_lifecycle_configuration.buckets["inventory"].rule : rule.noncurrent_version_expiration[0].noncurrent_days if rule.id == "expire-noncurrent-versions"]) == 30
    error_message = "Inventory noncurrent versions must expire after 30 days."
  }

  assert {
    condition = alltrue([
      for configuration in aws_s3_bucket_lifecycle_configuration.buckets :
      one([for rule in configuration.rule : rule.abort_incomplete_multipart_upload[0].days_after_initiation if rule.id == "abort-incomplete-multipart-uploads"]) == 7
    ])
    error_message = "Incomplete multipart uploads must be aborted after 7 days in every bucket."
  }
}

run "state_buckets_use_their_project_key_without_bucket_key" {
  command = plan

  assert {
    condition = alltrue([
      for key in ["alpha-tfstate", "beta-tfstate", "org-state"] :
      one(one(aws_s3_bucket_server_side_encryption_configuration.buckets[key].rule).apply_server_side_encryption_by_default).sse_algorithm == "aws:kms"
      && one(one(aws_s3_bucket_server_side_encryption_configuration.buckets[key].rule).apply_server_side_encryption_by_default).kms_master_key_id == aws_kms_key.keys[key].arn
    ])
    error_message = "Each state bucket and the org-state bucket must use SSE-KMS with its own key."
  }

  assert {
    condition     = alltrue([for configuration in aws_s3_bucket_server_side_encryption_configuration.buckets : one(configuration.rule).bucket_key_enabled == false])
    error_message = "No bucket may use an S3 Bucket Key, so every decrypt is its own KMS event."
  }

  assert {
    condition     = one(one(aws_s3_bucket_server_side_encryption_configuration.buckets["inventory"].rule).apply_server_side_encryption_by_default).sse_algorithm == "AES256"
    error_message = "The inventory bucket must use SSE-S3."
  }

  assert {
    condition     = alltrue([for key in aws_kms_key.keys : key.enable_key_rotation])
    error_message = "Every key must rotate."
  }
}

run "key_policy_grants_use_only_to_project_roles_and_administrator" {
  command = plan

  assert {
    condition = one([
      for statement in jsondecode(aws_kms_key.keys["alpha-tfstate"].policy).Statement : statement.Principal.AWS
      if statement.Sid == "UseByProjectRoles"
      ]) == [
      "arn:aws:iam::111111111111:role/alpha-infrastructure-tofu-plan",
      "arn:aws:iam::111111111111:role/alpha-infrastructure-tofu-apply",
    ]
    error_message = "Only alpha's plan and apply roles may use alpha's key."
  }

  assert {
    condition = one([
      for statement in jsondecode(aws_kms_key.keys["beta-tfstate"].policy).Statement : statement.Principal.AWS
      if statement.Sid == "UseByProjectRoles"
    ]) == ["arn:aws:iam::111111111111:role/beta-infrastructure-tofu-apply"]
    error_message = "Another project's roles must not appear in a project key's policy."
  }

  assert {
    condition = alltrue([
      for key in aws_kms_key.keys : one([
        for statement in jsondecode(key.policy).Statement : statement.Condition.ArnLike["aws:PrincipalArn"]
        if statement.Sid == "UseByAdministrator"
      ]) == "arn:aws:iam::111111111111:role/aws-reserved/sso.amazonaws.com/*/AWSReservedSSO_iac-admin_*"
    ])
    error_message = "Every key's administrator use must be limited to the iac-admin permission set's role."
  }

  assert {
    condition = alltrue(flatten([
      for key in aws_kms_key.keys : [
        for statement in jsondecode(key.policy).Statement : (
          statement.Effect == "Allow"
          && (statement.Sid == "UseByProjectRoles" || statement.Sid == "UseByAdministrator")
          && toset(statement.Action) == toset(["kms:Encrypt", "kms:Decrypt", "kms:GenerateDataKey"])
        )
        if statement.Sid != "AccountAdministration"
      ]
    ]))
    error_message = "Only the project roles and the administrator may use a key, for Encrypt, Decrypt and GenerateDataKey."
  }

  assert {
    condition = alltrue([
      for key in aws_kms_key.keys : length(setintersection(
        toset(one([for statement in jsondecode(key.policy).Statement : statement.Action if statement.Sid == "AccountAdministration"])),
        toset(["kms:Encrypt", "kms:Decrypt", "kms:GenerateDataKey", "kms:CreateGrant", "kms:ReEncryptFrom"]),
      )) == 0
    ])
    error_message = "Account administration must not include key use or grants."
  }

  assert {
    condition     = length([for statement in jsondecode(aws_kms_key.keys["org-state"].policy).Statement : statement if statement.Sid == "UseByProjectRoles"]) == 0
    error_message = "No project role may use the org-state key."
  }
}

run "bucket_policies_deny_insecure_transport_other_accounts_and_org_state_writes" {
  command = plan

  assert {
    condition = alltrue([
      for key, policy in aws_s3_bucket_policy.buckets : one([
        for statement in jsondecode(policy.policy).Statement : statement.Effect == "Deny" && statement.Condition.Bool["aws:SecureTransport"] == "false"
        if statement.Sid == "DenyInsecureTransport"
      ])
    ])
    error_message = "Every bucket must deny requests without TLS."
  }

  assert {
    condition = alltrue([
      for key, policy in aws_s3_bucket_policy.buckets : one([
        for statement in jsondecode(policy.policy).Statement : statement.Effect == "Deny" && statement.Condition.StringNotEquals["aws:PrincipalAccount"] == "111111111111"
        if statement.Sid == "DenyOtherAccounts"
      ])
    ])
    error_message = "Every bucket must deny principals outside the account."
  }

  assert {
    condition = one([
      for statement in jsondecode(aws_s3_bucket_policy.buckets["org-state"].policy).Statement : (
        statement.Effect == "Deny"
        && contains(statement.Action, "s3:PutObject")
        && statement.Condition.ArnNotLike["aws:PrincipalArn"] == "arn:aws:iam::111111111111:role/aws-reserved/sso.amazonaws.com/*/AWSReservedSSO_iac-admin_*"
      )
      if statement.Sid == "DenyWritesExceptAdministrator"
    ])
    error_message = "Only the administrator permission set may write the org-state bucket."
  }

  assert {
    condition = alltrue([
      for key in ["alpha-tfstate", "beta-tfstate", "inventory"] :
      length([for statement in jsondecode(aws_s3_bucket_policy.buckets[key].policy).Statement : statement if statement.Sid == "DenyWritesExceptAdministrator"]) == 0
    ])
    error_message = "Only the org-state bucket restricts writes to the administrator."
  }
}

run "rejects_project_name_with_upper_case" {
  command = plan

  variables {
    projects = {
      Alpha = { key_user_role_arns = ["arn:aws:iam::111111111111:role/alpha-plan"] }
    }
  }

  expect_failures = [var.projects]
}

run "rejects_project_name_too_long_for_bucket" {
  command = plan

  variables {
    projects = {
      abcdefghijklmnopqrstuvwxyzabcdefghijklmnopq = { key_user_role_arns = ["arn:aws:iam::111111111111:role/alpha-plan"] }
    }
  }

  expect_failures = [var.projects]
}

run "rejects_project_without_key_users" {
  command = plan

  variables {
    projects = {
      alpha = { key_user_role_arns = [] }
    }
  }

  expect_failures = [var.projects]
}

run "rejects_wildcard_key_user" {
  command = plan

  variables {
    projects = {
      alpha = { key_user_role_arns = ["arn:aws:iam::111111111111:role/*"] }
    }
  }

  expect_failures = [var.projects]
}

run "rejects_admin_pattern_outside_identity_center" {
  command = plan

  variables {
    admin_role_name_pattern = "admin-*"
  }

  expect_failures = [var.admin_role_name_pattern]
}

run "rejects_wildcard_admin_permission_set" {
  command = plan

  variables {
    admin_role_name_pattern = "aws-reserved/sso.amazonaws.com/*/AWSReservedSSO_*_*"
  }

  expect_failures = [var.admin_role_name_pattern]
}

run "rejects_admin_pattern_without_region_segment" {
  command = plan

  variables {
    admin_role_name_pattern = "aws-reserved/sso.amazonaws.com/AWSReservedSSO_iac-admin_*"
  }

  expect_failures = [var.admin_role_name_pattern]
}
