data "aws_caller_identity" "current" {}

data "aws_region" "current" {}

# SCPs need all features; a consolidated-billing organisation cannot attach them.
data "aws_organizations_organization" "organization" {
  lifecycle {
    postcondition {
      condition     = self.feature_set == "ALL"
      error_message = "The organisation's feature set must be ALL: service control policies need it."
    }
  }
}

# Identity Center is regional: this lists only the provider region's instance, and
# docs/state-backend.md enables it in eu-central-1 with every other resource.
data "aws_ssoadmin_instances" "identity_center" {
  lifecycle {
    postcondition {
      condition     = length(self.arns) == 1
      error_message = "IAM Identity Center must be enabled in the provider's region, eu-central-1 (docs/state-backend.md): the iac-read permission set is created in that instance."
    }
  }
}

locals {
  account_id        = data.aws_caller_identity.current.account_id
  organization_id   = data.aws_organizations_organization.organization.id
  trail_name        = "organization-trail"
  trail_arn         = "arn:aws:cloudtrail:${data.aws_region.current.region}:${local.account_id}:trail/${local.trail_name}"
  iac_object_arns   = [for arn in var.iac_bucket_arns : "${arn}/*"]
  sso_instance_arn  = tolist(data.aws_ssoadmin_instances.identity_center.arns)[0]
  trail_bucket_name = "organization-trail-${local.account_id}"
}

# Trail log bucket, in the management account.

resource "aws_s3_bucket" "trail" {
  bucket = local.trail_bucket_name

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_versioning" "trail" {
  bucket = aws_s3_bucket.trail.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "trail" {
  bucket = aws_s3_bucket.trail.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "trail" {
  bucket = aws_s3_bucket.trail.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "trail" {
  bucket = aws_s3_bucket.trail.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "trail" {
  bucket = aws_s3_bucket.trail.id

  rule {
    id     = "expire-logs"
    status = "Enabled"

    filter {}

    expiration {
      days = 365
    }

    noncurrent_version_expiration {
      noncurrent_days = 30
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

  depends_on = [aws_s3_bucket_versioning.trail]
}

# CloudTrail's organization trail bucket policy (CloudTrail docs, "Amazon S3 bucket policy
# for CloudTrail"), plus a deny on requests without TLS.
resource "aws_s3_bucket_policy" "trail" {
  bucket = aws_s3_bucket.trail.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "AWSCloudTrailAclCheck"
        Effect    = "Allow"
        Principal = { Service = "cloudtrail.amazonaws.com" }
        Action    = "s3:GetBucketAcl"
        Resource  = aws_s3_bucket.trail.arn
        Condition = { StringEquals = { "aws:SourceArn" = local.trail_arn } }
      },
      {
        Sid       = "AWSCloudTrailWrite"
        Effect    = "Allow"
        Principal = { Service = "cloudtrail.amazonaws.com" }
        Action    = "s3:PutObject"
        Resource = [
          "${aws_s3_bucket.trail.arn}/AWSLogs/${local.account_id}/*",
          "${aws_s3_bucket.trail.arn}/AWSLogs/${local.organization_id}/*",
        ]
        Condition = {
          StringEquals = {
            "s3:x-amz-acl"  = "bucket-owner-full-control"
            "aws:SourceArn" = local.trail_arn
          }
        }
      },
      {
        Sid       = "DenyInsecureTransport"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = [aws_s3_bucket.trail.arn, "${aws_s3_bucket.trail.arn}/*"]
        Condition = { Bool = { "aws:SecureTransport" = "false" } }
      },
    ]
  })

  depends_on = [aws_s3_bucket_public_access_block.trail]
}

# Member accounts cannot delete, stop or change an organization trail (CloudTrail docs,
# "Creating a trail for an organization").
resource "aws_cloudtrail" "organization" {
  name                          = local.trail_name
  s3_bucket_name                = aws_s3_bucket.trail.id
  is_organization_trail         = true
  is_multi_region_trail         = true
  include_global_service_events = true
  enable_log_file_validation    = true

  advanced_event_selector {
    name = "Management events, read and write"

    field_selector {
      field  = "eventCategory"
      equals = ["Management"]
    }
  }

  advanced_event_selector {
    name = "S3 data events on the iac buckets"

    field_selector {
      field  = "eventCategory"
      equals = ["Data"]
    }

    field_selector {
      field  = "resources.type"
      equals = ["AWS::S3::Object"]
    }

    field_selector {
      field       = "resources.ARN"
      starts_with = [for arn in var.iac_bucket_arns : "${arn}/"]
    }
  }

  depends_on = [aws_s3_bucket_policy.trail]
}

# Service control policies. They do not restrict the management account, and have no
# exception principal: undoing one means detaching it from the management account.

resource "aws_organizations_policy" "deny_leave" {
  name        = "deny-leave-organization"
  description = "No account may leave the organisation"
  type        = "SERVICE_CONTROL_POLICY"

  content = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid      = "DenyLeaveOrganization"
      Effect   = "Deny"
      Action   = "organizations:LeaveOrganization"
      Resource = "*"
    }]
  })
}

resource "aws_organizations_policy_attachment" "deny_leave" {
  policy_id = aws_organizations_policy.deny_leave.id
  target_id = data.aws_organizations_organization.organization.roots[0].id
}

resource "aws_organizations_policy" "iac_guardrails" {
  name        = "iac-guardrails"
  description = "Protect the iac account's state buckets, keys and the trail"
  type        = "SERVICE_CONTROL_POLICY"

  content = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ProtectStateBuckets"
        Effect   = "Deny"
        Action   = ["s3:DeleteBucket", "s3:PutBucketVersioning"]
        Resource = var.iac_bucket_arns
      },
      {
        Sid      = "ProtectStateObjectVersions"
        Effect   = "Deny"
        Action   = "s3:DeleteObjectVersion"
        Resource = local.iac_object_arns
      },
      {
        Sid      = "ProtectKeys"
        Effect   = "Deny"
        Action   = ["kms:ScheduleKeyDeletion", "kms:DisableKey", "kms:DeleteAlias"]
        Resource = "*"
      },
      {
        Sid      = "ProtectTrails"
        Effect   = "Deny"
        Action   = ["cloudtrail:DeleteTrail", "cloudtrail:StopLogging", "cloudtrail:UpdateTrail", "cloudtrail:PutEventSelectors"]
        Resource = "*"
      },
    ]
  })
}

resource "aws_organizations_policy_attachment" "iac_guardrails" {
  policy_id = aws_organizations_policy.iac_guardrails.id
  target_id = var.iac_account_id
}

# Read-only permission set: ViewOnlyAccess plus the named reads below, never a parameter
# value, a decrypt or a state object.

resource "aws_ssoadmin_permission_set" "read" {
  name             = var.read_permission_set_name
  description      = "Read-only: metadata, trail logs; no secrets or state"
  instance_arn     = local.sso_instance_arn
  session_duration = "PT12H"
}

resource "aws_ssoadmin_managed_policy_attachment" "read_view_only" {
  instance_arn       = local.sso_instance_arn
  permission_set_arn = aws_ssoadmin_permission_set.read.arn
  managed_policy_arn = "arn:aws:iam::aws:policy/job-function/ViewOnlyAccess"
}

resource "aws_ssoadmin_permission_set_inline_policy" "read" {
  instance_arn       = local.sso_instance_arn
  permission_set_arn = aws_ssoadmin_permission_set.read.arn

  inline_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # Reads ViewOnlyAccess lacks: account and organisation details, trail status,
        # parameter names and key IDs, inline role policies, access key metadata.
        Sid    = "NamedReads"
        Effect = "Allow"
        Action = [
          "cloudtrail:GetTrailStatus",
          "iam:GetRolePolicy",
          "iam:ListAccessKeys",
          "organizations:DescribeAccount",
          "organizations:DescribeOrganization",
          "organizations:ListPoliciesForTarget",
          "s3:ListBucket",
          "ssm:DescribeParameters",
        ]
        Resource = "*"
      },
      {
        Sid      = "ReadTrailLogs"
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = "${aws_s3_bucket.trail.arn}/*"
      },
      {
        Sid      = "DenySecretValues"
        Effect   = "Deny"
        Action   = ["ssm:GetParameter*", "kms:Decrypt"]
        Resource = "*"
      },
      {
        Sid      = "DenyStateObjects"
        Effect   = "Deny"
        Action   = "s3:GetObject*"
        Resource = local.iac_object_arns
      },
    ]
  })
}
