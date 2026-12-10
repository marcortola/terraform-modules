output "trail_arn" {
  description = "ARN of the organization trail"
  value       = aws_cloudtrail.organization.arn
}

output "trail_bucket_name" {
  description = "Name of the trail's log bucket, in the management account; S3 data events are read from its objects"
  value       = aws_s3_bucket.trail.bucket
}

output "iac_guardrails_policy_id" {
  description = "ID of the SCP attached to the iac account"
  value       = aws_organizations_policy.iac_guardrails.id
}

output "deny_leave_policy_id" {
  description = "ID of the SCP attached to the organisation root"
  value       = aws_organizations_policy.deny_leave.id
}

output "read_permission_set_arn" {
  description = "ARN of the read-only permission set; assign it per account in IAM Identity Center"
  value       = aws_ssoadmin_permission_set.read.arn
}
