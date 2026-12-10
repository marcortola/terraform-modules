# Plan-only tests with a mocked AWS provider; they need no AWS credentials. Policies are
# checked on their decoded JSON.

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "111111111111"
    }
  }

  mock_data "aws_region" {
    defaults = {
      region = "eu-central-1"
    }
  }

  mock_resource "aws_iam_openid_connect_provider" {
    defaults = {
      arn = "arn:aws:iam::111111111111:oidc-provider/token.actions.githubusercontent.com"
    }
  }
}

variables {
  infrastructure_repositories = {
    alpha-infrastructure = {
      project        = "alpha"
      subject_prefix = "repo:example-owner@1001/alpha-infrastructure@2001"
      apply_subject  = "repo:example-owner@1001/alpha-infrastructure@2001:ref:refs/heads/main:event_name:workflow_dispatch:workflow_ref:example-owner/alpha-infrastructure/.github/workflows/11-tofu-apply.yml@refs/heads/main"
    }
    beta-infrastructure = {
      project        = "beta"
      subject_prefix = "repo:example-owner@1001/beta-infrastructure@2002"
      apply_subject  = "repo:example-owner@1001/beta-infrastructure@2002:ref:refs/heads/main:event_name:workflow_dispatch:workflow_ref:example-owner/beta-infrastructure/.github/workflows/11-tofu-apply.yml@refs/heads/main"
    }
  }

  projects = {
    alpha = {
      state_bucket_arn = "arn:aws:s3:::alpha-tfstate-111111111111"
      state_key_arn    = "arn:aws:kms:eu-central-1:111111111111:key/00000000-0000-0000-0000-00000000000a"
    }
    beta = {
      state_bucket_arn = "arn:aws:s3:::beta-tfstate-111111111111"
      state_key_arn    = "arn:aws:kms:eu-central-1:111111111111:key/00000000-0000-0000-0000-00000000000b"
    }
  }

  inventory_bucket_arn = "arn:aws:s3:::inventory-111111111111"
  org_state_bucket_arn = "arn:aws:s3:::org-state-111111111111"

  workload_role_arns = {
    alpha-infrastructure = {
      plan  = ["arn:aws:iam::222222222222:role/alpha-backups-read"]
      apply = ["arn:aws:iam::222222222222:role/alpha-backups-apply"]
    }
  }

  app_repositories = {
    alpha-app = {
      subject_prefix       = "repo:example-owner@1001/alpha-app@3001"
      environments         = ["production", "staging"]
      inventory_object_key = "alpha/server.json"
    }
  }
}

run "provider_trusts_github_with_sts_audience" {
  command = plan

  assert {
    condition     = aws_iam_openid_connect_provider.github.url == "https://token.actions.githubusercontent.com"
    error_message = "The OIDC provider must be GitHub Actions' issuer."
  }

  assert {
    condition     = aws_iam_openid_connect_provider.github.client_id_list == toset(["sts.amazonaws.com"])
    error_message = "The OIDC provider's only audience must be sts.amazonaws.com."
  }

  assert {
    condition     = toset(keys(output.plan_role_arns)) == toset(["alpha-infrastructure", "beta-infrastructure"]) && toset(keys(output.apply_role_arns)) == toset(["alpha-infrastructure", "beta-infrastructure"]) && toset(keys(output.inventory_reader_role_arns)) == toset(["alpha-app"])
    error_message = "Expected a plan and apply role per infrastructure repository and a reader role per app repository."
  }
}

run "every_trust_pins_audience_and_immutable_subjects" {
  command = plan

  assert {
    condition = alltrue(flatten([
      for role in concat(values(aws_iam_role.plan), values(aws_iam_role.apply), values(aws_iam_role.inventory_reader)) : [
        for statement in jsondecode(role.assume_role_policy).Statement : (
          statement.Action == "sts:AssumeRoleWithWebIdentity"
          && statement.Principal.Federated == "arn:aws:iam::111111111111:oidc-provider/token.actions.githubusercontent.com"
          && statement.Condition.StringEquals["token.actions.githubusercontent.com:aud"] == "sts.amazonaws.com"
        )
      ]
    ]))
    error_message = "Every trust must be the GitHub OIDC provider with aud pinned to sts.amazonaws.com."
  }

  assert {
    condition = alltrue(flatten([
      for role in concat(values(aws_iam_role.plan), values(aws_iam_role.apply), values(aws_iam_role.inventory_reader)) : [
        for statement in jsondecode(role.assume_role_policy).Statement : [
          for subject in flatten([
            try(statement.Condition.StringLike["token.actions.githubusercontent.com:sub"], []),
            try(statement.Condition.StringEquals["token.actions.githubusercontent.com:sub"], []),
          ]) : can(regex("^repo:[A-Za-z0-9-]+@[0-9]+/[A-Za-z0-9._-]+@[0-9]+:", subject))
        ]
      ]
    ]))
    error_message = "Every trusted subject must be in the immutable form repo:OWNER@OWNER-ID/REPO@REPO-ID."
  }
}

run "plan_trust_allows_pull_requests_and_main_only" {
  command = plan

  assert {
    condition = jsondecode(aws_iam_role.plan["alpha-infrastructure"].assume_role_policy).Statement[0].Condition.StringLike["token.actions.githubusercontent.com:sub"] == [
      "repo:example-owner@1001/alpha-infrastructure@2001:pull_request:*",
      "repo:example-owner@1001/alpha-infrastructure@2001:ref:refs/heads/main:*",
    ]
    error_message = "The plan role must trust only its repository's pull_request and main subjects."
  }

  assert {
    condition     = !can(jsondecode(aws_iam_role.plan["alpha-infrastructure"].assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"])
    error_message = "The plan role must not trust a further exact subject."
  }
}

run "apply_trust_is_one_exact_subject" {
  command = plan

  assert {
    condition     = jsondecode(aws_iam_role.apply["alpha-infrastructure"].assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] == "repo:example-owner@1001/alpha-infrastructure@2001:ref:refs/heads/main:event_name:workflow_dispatch:workflow_ref:example-owner/alpha-infrastructure/.github/workflows/11-tofu-apply.yml@refs/heads/main"
    error_message = "The apply role must trust exactly the apply workflow's subject."
  }

  assert {
    condition     = !can(jsondecode(aws_iam_role.apply["alpha-infrastructure"].assume_role_policy).Statement[0].Condition.StringLike)
    error_message = "The apply trust must have no StringLike condition."
  }

  assert {
    condition     = length(jsondecode(aws_iam_role.apply["alpha-infrastructure"].assume_role_policy).Statement) == 1
    error_message = "The apply trust must have one statement."
  }
}

run "reader_trust_names_each_environment" {
  command = plan

  assert {
    condition = jsondecode(aws_iam_role.inventory_reader["alpha-app"].assume_role_policy).Statement[0].Condition.StringLike["token.actions.githubusercontent.com:sub"] == [
      "repo:example-owner@1001/alpha-app@3001:environment:production",
      "repo:example-owner@1001/alpha-app@3001:environment:production:*",
      "repo:example-owner@1001/alpha-app@3001:environment:staging",
      "repo:example-owner@1001/alpha-app@3001:environment:staging:*",
    ]
    error_message = "The reader role must trust only its repository's deploy environments."
  }
}

run "plan_role_reads_state_and_read_tokens_only" {
  command = plan

  assert {
    condition = toset(flatten([
      for statement in jsondecode(aws_iam_role_policy.plan["alpha-infrastructure"].policy).Statement : statement.Action if statement.Effect == "Allow"
    ])) == toset(["s3:ListBucket", "s3:GetObject", "kms:Decrypt", "kms:GenerateDataKey", "ssm:GetParameter", "sts:AssumeRole"])
    error_message = "The plan role may only list and read state, use the key for Decrypt and GenerateDataKey, read parameters and assume roles."
  }

  assert {
    condition = one([
      for statement in jsondecode(aws_iam_role_policy.plan["alpha-infrastructure"].policy).Statement : statement.Action
      if statement.Sid == "UseStateKey"
      ]) == ["kms:Decrypt", "kms:GenerateDataKey"] && one([
      for statement in jsondecode(aws_iam_role_policy.plan["alpha-infrastructure"].policy).Statement : statement.Resource
      if statement.Sid == "UseStateKey"
    ]) == "arn:aws:kms:eu-central-1:111111111111:key/00000000-0000-0000-0000-00000000000a"
    error_message = "The plan role must have kms:Decrypt and kms:GenerateDataKey on its own project key."
  }

  assert {
    condition = one([
      for statement in jsondecode(aws_iam_role_policy.plan["alpha-infrastructure"].policy).Statement : statement.Resource
      if statement.Action == "sts:AssumeRole"
    ]) == ["arn:aws:iam::222222222222:role/alpha-backups-read"]
    error_message = "The plan role must be able to assume exactly its named read role."
  }

  assert {
    condition = one([
      for statement in jsondecode(aws_iam_role_policy.plan["alpha-infrastructure"].policy).Statement : statement.Resource
      if statement.Action == "ssm:GetParameter"
    ]) == "arn:aws:ssm:eu-central-1:111111111111:parameter/iac/alpha/*-read"
    error_message = "The plan role must read only its project's -read parameters."
  }

  assert {
    condition = alltrue(flatten([
      for statement in jsondecode(aws_iam_role_policy.plan["alpha-infrastructure"].policy).Statement : [
        for resource in flatten([statement.Resource]) : !endswith(resource, "-rw") && !startswith(resource, "arn:aws:s3:::inventory-") && !startswith(resource, "arn:aws:s3:::beta-")
      ]
    ]))
    error_message = "The plan role must not reach -rw parameters, the inventory or another project's state."
  }

  assert {
    condition     = length([for statement in jsondecode(aws_iam_role_policy.plan["beta-infrastructure"].policy).Statement : statement if statement.Action == "sts:AssumeRole"]) == 0
    error_message = "A plan role without workload read roles must not be able to assume any role."
  }
}

run "apply_role_writes_its_state_and_is_denied_org_state" {
  command = plan

  assert {
    condition = one([
      for statement in jsondecode(aws_iam_role_policy.apply["alpha-infrastructure"].policy).Statement : statement.Resource
      if statement.Effect == "Deny"
    ]) == ["arn:aws:s3:::org-state-111111111111", "arn:aws:s3:::org-state-111111111111/*"]
    error_message = "The apply role must be explicitly denied the org-state bucket and its objects."
  }

  assert {
    condition = one([
      for statement in jsondecode(aws_iam_role_policy.apply["alpha-infrastructure"].policy).Statement : statement.Action
      if statement.Effect == "Deny"
    ]) == "s3:*"
    error_message = "The org-state deny must cover every S3 action."
  }

  assert {
    condition = one([
      for statement in jsondecode(aws_iam_role_policy.apply["alpha-infrastructure"].policy).Statement : statement.Resource
      if statement.Sid == "ReadWriteState"
    ]) == "arn:aws:s3:::alpha-tfstate-111111111111/*"
    error_message = "The apply role must write only its own project's state bucket."
  }

  assert {
    condition = one([
      for statement in jsondecode(aws_iam_role_policy.apply["alpha-infrastructure"].policy).Statement : statement.Resource
      if statement.Action == "s3:DeleteObject"
    ]) == "arn:aws:s3:::alpha-tfstate-111111111111/*.tflock"
    error_message = "The apply role may delete only lockfiles."
  }

  assert {
    condition = one([
      for statement in jsondecode(aws_iam_role_policy.apply["alpha-infrastructure"].policy).Statement : statement.Resource
      if statement.Action == "ssm:GetParameter"
    ]) == "arn:aws:ssm:eu-central-1:111111111111:parameter/iac/alpha/*-rw"
    error_message = "The apply role must read only its project's -rw parameters."
  }

  assert {
    condition = one([
      for statement in jsondecode(aws_iam_role_policy.apply["alpha-infrastructure"].policy).Statement : statement.Resource
      if statement.Sid == "WriteInventory"
    ]) == "arn:aws:s3:::inventory-111111111111/alpha/*"
    error_message = "The apply role must write only its project's inventory prefix."
  }

  assert {
    condition = one([
      for statement in jsondecode(aws_iam_role_policy.apply["alpha-infrastructure"].policy).Statement : statement.Resource
      if statement.Action == "sts:AssumeRole"
    ]) == ["arn:aws:iam::222222222222:role/alpha-backups-apply"]
    error_message = "The apply role must be able to assume exactly its named workload apply role."
  }
}

run "reader_reads_only_its_object" {
  command = plan

  assert {
    condition     = jsondecode(aws_iam_role_policy.inventory_reader["alpha-app"].policy).Statement == [{ Sid = "ReadInventoryObject", Effect = "Allow", Action = "s3:GetObject", Resource = "arn:aws:s3:::inventory-111111111111/alpha/server.json" }]
    error_message = "The reader role must have s3:GetObject on its one inventory object and nothing else."
  }
}

run "rejects_name_based_subject_prefix" {
  command = plan

  variables {
    app_repositories = {
      alpha-app = {
        subject_prefix       = "repo:example-owner/alpha-app"
        environments         = ["production"]
        inventory_object_key = "alpha/server.json"
      }
    }
  }

  expect_failures = [var.app_repositories]
}

run "rejects_wildcard_apply_subject" {
  command = plan

  variables {
    infrastructure_repositories = {
      alpha-infrastructure = {
        project        = "alpha"
        subject_prefix = "repo:example-owner@1001/alpha-infrastructure@2001"
        apply_subject  = "repo:example-owner@1001/alpha-infrastructure@2001:ref:refs/heads/main:*"
      }
    }
    workload_role_arns = {}
  }

  expect_failures = [var.infrastructure_repositories]
}

run "rejects_apply_subject_of_another_repository" {
  command = plan

  variables {
    infrastructure_repositories = {
      alpha-infrastructure = {
        project        = "alpha"
        subject_prefix = "repo:example-owner@1001/alpha-infrastructure@2001"
        apply_subject  = "repo:example-owner@1001/beta-infrastructure@2002:ref:refs/heads/main:event_name:workflow_dispatch"
      }
    }
    workload_role_arns = {}
  }

  expect_failures = [var.infrastructure_repositories]
}

run "rejects_repository_of_unknown_project" {
  command = plan

  variables {
    infrastructure_repositories = {
      gamma-infrastructure = {
        project        = "gamma"
        subject_prefix = "repo:example-owner@1001/gamma-infrastructure@2003"
        apply_subject  = "repo:example-owner@1001/gamma-infrastructure@2003:ref:refs/heads/main:event_name:workflow_dispatch"
      }
    }
    workload_role_arns = {}
  }

  expect_failures = [var.projects]
}

run "rejects_workload_roles_of_unknown_repository" {
  command = plan

  variables {
    workload_role_arns = {
      gamma-infrastructure = { plan = ["arn:aws:iam::222222222222:role/gamma-read"] }
    }
  }

  expect_failures = [var.workload_role_arns]
}

run "rejects_wildcard_inventory_object" {
  command = plan

  variables {
    app_repositories = {
      alpha-app = {
        subject_prefix       = "repo:example-owner@1001/alpha-app@3001"
        environments         = ["production"]
        inventory_object_key = "alpha/*"
      }
    }
  }

  expect_failures = [var.app_repositories]
}
