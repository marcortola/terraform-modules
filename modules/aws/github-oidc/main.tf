data "aws_caller_identity" "current" {}

data "aws_region" "current" {}

locals {
  audience      = "sts.amazonaws.com"
  aud_condition = "token.actions.githubusercontent.com:aud"
  sub_condition = "token.actions.githubusercontent.com:sub"

  ssm_parameter_arn_prefix = "arn:aws:ssm:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:parameter/iac"
}

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = [local.audience]
}

# Trusts are written only for the immutable subject form and the customised sub of
# infrastructure repositories (docs/state-backend.md). The ":" after main keeps a branch
# such as main-x out.
resource "aws_iam_role" "plan" {
  for_each = var.infrastructure_repositories

  name        = "${each.key}-tofu-plan"
  description = "OpenTofu plans of ${each.key}: reads state and -read tokens"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "GitHubActionsPlan"
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.github.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = { (local.aud_condition) = local.audience }
        StringLike = {
          (local.sub_condition) = [
            "${each.value.subject_prefix}:pull_request:*",
            "${each.value.subject_prefix}:ref:refs/heads/main:*",
          ]
        }
      }
    }]
  })
}

resource "aws_iam_role" "apply" {
  for_each = var.infrastructure_repositories

  name        = "${each.key}-tofu-apply"
  description = "OpenTofu applies of ${each.key}: writes state, reads -rw tokens"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "GitHubActionsApply"
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.github.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          (local.aud_condition) = local.audience
          (local.sub_condition) = each.value.apply_subject
        }
      }
    }]
  })
}

# A job running in an environment presents environment:<name> in place of its ref. The
# exact form matches the default sub, the ":*" form a customised one.
resource "aws_iam_role" "inventory_reader" {
  for_each = var.app_repositories

  name        = "${each.key}-inventory-reader"
  description = "Deploys of ${each.key}: read one inventory object"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "GitHubActionsDeploy"
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.github.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = { (local.aud_condition) = local.audience }
        StringLike = {
          (local.sub_condition) = flatten([
            for environment in each.value.environments : [
              "${each.value.subject_prefix}:environment:${environment}",
              "${each.value.subject_prefix}:environment:${environment}:*",
            ]
          ])
        }
      }
    }]
  })
}

# Plans run with -lock=false, so the plan role writes nothing: no s3:PutObject. The aws_kms
# key provider calls GenerateDataKey on every run, plans included.
resource "aws_iam_role_policy" "plan" {
  for_each = var.infrastructure_repositories

  name = "tofu-plan"
  role = aws_iam_role.plan[each.key].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [
        {
          Sid      = "ListStateBucket"
          Effect   = "Allow"
          Action   = "s3:ListBucket"
          Resource = var.projects[each.value.project].state_bucket_arn
        },
        {
          Sid      = "ReadState"
          Effect   = "Allow"
          Action   = "s3:GetObject"
          Resource = "${var.projects[each.value.project].state_bucket_arn}/*"
        },
        {
          Sid      = "UseStateKey"
          Effect   = "Allow"
          Action   = ["kms:Decrypt", "kms:GenerateDataKey"]
          Resource = var.projects[each.value.project].state_key_arn
        },
        {
          Sid      = "ReadPlanTokens"
          Effect   = "Allow"
          Action   = "ssm:GetParameter"
          Resource = "${local.ssm_parameter_arn_prefix}/${each.value.project}/*-read"
        },
      ],
      length(try(var.workload_role_arns[each.key].plan, [])) > 0 ? [
        {
          Sid      = "AssumeWorkloadReadRoles"
          Effect   = "Allow"
          Action   = "sts:AssumeRole"
          Resource = var.workload_role_arns[each.key].plan
        },
      ] : [],
    )
  })
}

resource "aws_iam_role_policy" "apply" {
  for_each = var.infrastructure_repositories

  name = "tofu-apply"
  role = aws_iam_role.apply[each.key].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [
        {
          Sid      = "ListStateBucket"
          Effect   = "Allow"
          Action   = "s3:ListBucket"
          Resource = var.projects[each.value.project].state_bucket_arn
        },
        {
          Sid      = "ReadWriteState"
          Effect   = "Allow"
          Action   = ["s3:GetObject", "s3:PutObject"]
          Resource = "${var.projects[each.value.project].state_bucket_arn}/*"
        },
        {
          # Unlocking deletes the lockfile; state objects are never deleted by an apply.
          Sid      = "ReleaseStateLock"
          Effect   = "Allow"
          Action   = "s3:DeleteObject"
          Resource = "${var.projects[each.value.project].state_bucket_arn}/*.tflock"
        },
        {
          Sid      = "UseStateKey"
          Effect   = "Allow"
          Action   = ["kms:Encrypt", "kms:Decrypt", "kms:GenerateDataKey"]
          Resource = var.projects[each.value.project].state_key_arn
        },
        {
          Sid      = "ReadApplyTokens"
          Effect   = "Allow"
          Action   = "ssm:GetParameter"
          Resource = "${local.ssm_parameter_arn_prefix}/${each.value.project}/*-rw"
        },
        {
          Sid      = "WriteInventory"
          Effect   = "Allow"
          Action   = "s3:PutObject"
          Resource = "${var.inventory_bucket_arn}/${each.value.project}/*"
        },
        {
          Sid      = "DenyOrgState"
          Effect   = "Deny"
          Action   = "s3:*"
          Resource = [var.org_state_bucket_arn, "${var.org_state_bucket_arn}/*"]
        },
      ],
      length(try(var.workload_role_arns[each.key].apply, [])) > 0 ? [
        {
          Sid      = "AssumeWorkloadApplyRoles"
          Effect   = "Allow"
          Action   = "sts:AssumeRole"
          Resource = var.workload_role_arns[each.key].apply
        },
      ] : [],
    )
  })
}

resource "aws_iam_role_policy" "inventory_reader" {
  for_each = var.app_repositories

  name = "inventory-read"
  role = aws_iam_role.inventory_reader[each.key].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid      = "ReadInventoryObject"
      Effect   = "Allow"
      Action   = "s3:GetObject"
      Resource = "${var.inventory_bucket_arn}/${each.value.inventory_object_key}"
    }]
  })
}
