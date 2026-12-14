# The contract between the infrastructure pipeline and the app pipeline:
# Terraform publishes what the deploy workflow needs to know as SSM parameters,
# and the workflow reads them. Neither has to parse the other's files or state.
locals {
  ssm_prefix = "/${var.project}/${local.region}"

  ssm_parameters = merge(
    {
      cluster_name     = module.eks.cluster_name
      vpc_id           = module.vpc.vpc_id
      certificate_arn  = aws_acm_certificate_validation.app.certificate_arn
      image_repository = "${local.account_id}.dkr.ecr.${local.region}.amazonaws.com/${var.project}"
      app_hostname     = var.app_hostname
    },
    # Only the primary region has a database. Both regions' deployments read
    # this one parameter (from us-east-1) to learn where it is.
    var.is_primary ? { db_host = aws_db_instance.this[0].address } : {}
  )
}

resource "aws_ssm_parameter" "outputs" {
  for_each = local.ssm_parameters

  name  = "${local.ssm_prefix}/${each.key}"
  type  = "String"
  value = each.value
}
