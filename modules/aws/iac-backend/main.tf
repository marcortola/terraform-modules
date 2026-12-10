data "aws_caller_identity" "current" {}

locals {
  account_id             = data.aws_caller_identity.current.account_id
  account_root_arn       = "arn:aws:iam::${local.account_id}:root"
  admin_role_arn_pattern = "arn:aws:iam::${local.account_id}:role/${var.admin_role_name_pattern}"

  # One KMS key per project for its state and its /iac/<project>/* SSM parameters, plus the
  # org-state key, which only the administrator permission set uses. Keyed by alias name.
  keys = merge(
    { for project, config in var.projects : "${project}-tfstate" => config.key_user_role_arns },
    { "org-state" = [] },
  )

  # Every bucket, keyed by its name without the account ID suffix. kms_key is the key of
  # local.keys that encrypts it, or null for SSE-S3.
  buckets = merge(
    {
      for project in keys(var.projects) : "${project}-tfstate" => {
        kms_key         = "${project}-tfstate"
        noncurrent_days = 90
        admin_writes    = false
      }
    },
    {
      inventory = {
        kms_key         = null
        noncurrent_days = 30
        admin_writes    = false
      }
      org-state = {
        kms_key         = "org-state"
        noncurrent_days = 90
        admin_writes    = true
      }
    },
  )

  # Key administration for the account's IAM policies. No kms:CreateGrant, since a grant
  # could hand Decrypt to a principal the key policy does not name.
  key_admin_actions = [
    "kms:CancelKeyDeletion",
    "kms:CreateAlias",
    "kms:DeleteAlias",
    "kms:DescribeKey",
    "kms:DisableKey",
    "kms:DisableKeyRotation",
    "kms:EnableKey",
    "kms:EnableKeyRotation",
    "kms:GetKeyPolicy",
    "kms:GetKeyRotationStatus",
    "kms:ListAliases",
    "kms:ListGrants",
    "kms:ListKeyPolicies",
    "kms:ListResourceTags",
    "kms:PutKeyPolicy",
    "kms:RevokeGrant",
    "kms:RotateKeyOnDemand",
    "kms:ScheduleKeyDeletion",
    "kms:TagResource",
    "kms:UntagResource",
    "kms:UpdateAlias",
    "kms:UpdateKeyDescription",
  ]

  key_use_actions = ["kms:Encrypt", "kms:Decrypt", "kms:GenerateDataKey"]
}

resource "aws_kms_key" "keys" {
  for_each = local.keys

  description             = "OpenTofu state: ${each.key}"
  enable_key_rotation     = true
  deletion_window_in_days = 30

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [
        {
          Sid       = "AccountAdministration"
          Effect    = "Allow"
          Principal = { AWS = local.account_root_arn }
          Action    = local.key_admin_actions
          Resource  = "*"
        },
        {
          # The account principal delegates to IAM, so the administrator role also needs an
          # identity policy allowing these actions; the condition limits it to that role.
          Sid       = "UseByAdministrator"
          Effect    = "Allow"
          Principal = { AWS = local.account_root_arn }
          Action    = local.key_use_actions
          Resource  = "*"
          Condition = { ArnLike = { "aws:PrincipalArn" = local.admin_role_arn_pattern } }
        },
      ],
      length(each.value) > 0 ? [
        {
          Sid       = "UseByProjectRoles"
          Effect    = "Allow"
          Principal = { AWS = each.value }
          Action    = local.key_use_actions
          Resource  = "*"
        },
      ] : [],
    )
  })

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_kms_alias" "key_aliases" {
  for_each = local.keys

  name          = "alias/${each.key}"
  target_key_id = aws_kms_key.keys[each.key].key_id
}

resource "aws_s3_bucket" "buckets" {
  for_each = local.buckets

  bucket = "${each.key}-${local.account_id}"

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_versioning" "buckets" {
  for_each = local.buckets

  bucket = aws_s3_bucket.buckets[each.key].id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "buckets" {
  for_each = local.buckets

  bucket = aws_s3_bucket.buckets[each.key].id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = each.value.kms_key == null ? "AES256" : "aws:kms"
      kms_master_key_id = each.value.kms_key == null ? null : aws_kms_key.keys[each.value.kms_key].arn
    }

    # No S3 Bucket Key: every object read is then its own KMS Decrypt event in CloudTrail.
    bucket_key_enabled = false
  }
}

resource "aws_s3_bucket_public_access_block" "buckets" {
  for_each = local.buckets

  bucket = aws_s3_bucket.buckets[each.key].id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "buckets" {
  for_each = local.buckets

  bucket = aws_s3_bucket.buckets[each.key].id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "buckets" {
  for_each = local.buckets

  bucket = aws_s3_bucket.buckets[each.key].id

  rule {
    id     = "expire-noncurrent-versions"
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = each.value.noncurrent_days
    }

    # Every unlock deletes the .tflock object; this removes the delete marker once no
    # noncurrent version is left behind it.
    expiration {
      expired_object_delete_marker = true
    }
  }

  rule {
    id     = "abort-incomplete-multipart-uploads"
    status = "Enabled"

    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  depends_on = [aws_s3_bucket_versioning.buckets]
}

resource "aws_s3_bucket_policy" "buckets" {
  for_each = local.buckets

  bucket = aws_s3_bucket.buckets[each.key].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [
        {
          Sid       = "DenyInsecureTransport"
          Effect    = "Deny"
          Principal = "*"
          Action    = "s3:*"
          Resource  = [aws_s3_bucket.buckets[each.key].arn, "${aws_s3_bucket.buckets[each.key].arn}/*"]
          Condition = { Bool = { "aws:SecureTransport" = "false" } }
        },
        {
          Sid       = "DenyOtherAccounts"
          Effect    = "Deny"
          Principal = "*"
          Action    = "s3:*"
          Resource  = [aws_s3_bucket.buckets[each.key].arn, "${aws_s3_bucket.buckets[each.key].arn}/*"]
          Condition = { StringNotEquals = { "aws:PrincipalAccount" = local.account_id } }
        },
      ],
      each.value.admin_writes ? [
        {
          Sid       = "DenyWritesExceptAdministrator"
          Effect    = "Deny"
          Principal = "*"
          Action    = ["s3:PutObject", "s3:DeleteObject", "s3:DeleteObjectVersion"]
          Resource  = "${aws_s3_bucket.buckets[each.key].arn}/*"
          Condition = { ArnNotLike = { "aws:PrincipalArn" = local.admin_role_arn_pattern } }
        },
      ] : [],
    )
  })

  depends_on = [aws_s3_bucket_public_access_block.buckets]
}
