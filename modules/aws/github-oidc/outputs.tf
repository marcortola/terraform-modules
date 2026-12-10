output "oidc_provider_arn" {
  description = "ARN of the GitHub Actions OIDC provider"
  value       = aws_iam_openid_connect_provider.github.arn
}

output "plan_role_arns" {
  description = "Plan role ARN per infrastructure repository; a repository variable holds it as role-to-assume"
  value       = { for key, role in aws_iam_role.plan : key => role.arn }
}

output "apply_role_arns" {
  description = "Apply role ARN per infrastructure repository"
  value       = { for key, role in aws_iam_role.apply : key => role.arn }
}

output "inventory_reader_role_arns" {
  description = "Inventory reader role ARN per app repository"
  value       = { for key, role in aws_iam_role.inventory_reader : key => role.arn }
}
