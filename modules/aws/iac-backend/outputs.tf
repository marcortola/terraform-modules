output "projects" {
  description = "Per project: state bucket name and ARN, key ARN and alias. Pass it to aws/github-oidc's projects."
  value = {
    for project in keys(var.projects) : project => {
      state_bucket_name = aws_s3_bucket.buckets["${project}-tfstate"].bucket
      state_bucket_arn  = aws_s3_bucket.buckets["${project}-tfstate"].arn
      state_key_arn     = aws_kms_key.keys["${project}-tfstate"].arn
      state_key_alias   = aws_kms_alias.key_aliases["${project}-tfstate"].name
    }
  }
}

output "inventory_bucket_name" {
  description = "Name of the inventory bucket, objects keyed <project>/<root>.json"
  value       = aws_s3_bucket.buckets["inventory"].bucket
}

output "inventory_bucket_arn" {
  description = "ARN of the inventory bucket"
  value       = aws_s3_bucket.buckets["inventory"].arn
}

output "org_state_bucket_name" {
  description = "Name of the bucket holding the organisation root's state"
  value       = aws_s3_bucket.buckets["org-state"].bucket
}

output "org_state_bucket_arn" {
  description = "ARN of the bucket holding the organisation root's state"
  value       = aws_s3_bucket.buckets["org-state"].arn
}

output "org_state_key_arn" {
  description = "ARN of the org-state KMS key (alias/org-state)"
  value       = aws_kms_key.keys["org-state"].arn
}

# The guardrail SCP denies s3:PutBucketVersioning on these buckets, so the list waits for
# versioning to be on: an SCP attached earlier would refuse to enable it.
output "guarded_bucket_arns" {
  description = "ARNs of every state, inventory and org-state bucket, once versioning is on. Pass it to aws/org-guardrails' iac_bucket_arns."
  value       = sort([for bucket in aws_s3_bucket.buckets : bucket.arn])
  depends_on  = [aws_s3_bucket_versioning.buckets]
}
