# The contract between the infrastructure pipeline and the app pipeline:
# Terraform publishes what the deploy workflow needs to know as SSM parameters,
# and the workflow reads them. Neither has to parse the other's files or state.
locals {
  ssm_prefix = "/${var.project}/${local.region}"

  ssm_parameters = {
    cluster_name     = module.eks.cluster_name
    vpc_id           = module.vpc.vpc_id
    certificate_arn  = aws_acm_certificate_validation.app.certificate_arn
    image_repository = "${local.account_id}.dkr.ecr.${local.region}.amazonaws.com/${var.project}"
    app_hostname     = var.app_hostname
  }
}

resource "aws_ssm_parameter" "outputs" {
  for_each = local.ssm_parameters

  name  = "${local.ssm_prefix}/${each.key}"
  type  = "String"
  value = each.value
}
