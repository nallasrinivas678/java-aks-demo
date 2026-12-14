output "vpc_id" {
  value = module.vpc.vpc_id
}

output "vpc_cidr" {
  value = module.vpc.vpc_cidr_block
}

output "private_route_table_ids" {
  value = module.vpc.private_route_table_ids
}

output "cluster_name" {
  value = module.eks.cluster_name
}

output "db_instance_id" {
  description = "null in the standby region (it has no database)."
  value       = one(aws_db_instance.this[*].identifier)
}

output "db_host" {
  description = "null in the standby region."
  value       = one(aws_db_instance.this[*].address)
}

output "certificate_arn" {
  value = aws_acm_certificate_validation.app.certificate_arn
}

output "kubeconfig_command" {
  value = "aws eks update-kubeconfig --region ${local.region} --name ${module.eks.cluster_name}"
}
