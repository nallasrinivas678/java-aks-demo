output "state_bucket" {
  description = "Set as the GitHub repository variable TF_STATE_BUCKET."
  value       = aws_s3_bucket.state.bucket
}

output "state_replica_bucket" {
  description = "Use this backend bucket (region = secondary) if the primary region is unavailable."
  value       = aws_s3_bucket.state_replica.bucket
}

output "role_arns" {
  description = "Set these as GitHub repository variables (see docs/SETUP.md)."
  value = {
    AWS_PLAN_ROLE_ARN   = aws_iam_role.ci["gh-terraform-plan"].arn
    AWS_APPLY_ROLE_ARN  = aws_iam_role.ci["gh-terraform-apply"].arn
    AWS_DEPLOY_ROLE_ARN = aws_iam_role.ci["gh-deploy"].arn
    AWS_DR_ROLE_ARN     = aws_iam_role.ci["gh-dr"].arn
  }
}
