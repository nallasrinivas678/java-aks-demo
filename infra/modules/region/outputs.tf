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

output "db_cluster_arn" {
  value = aws_rds_cluster.this.arn
}

output "db_cluster_reader_endpoint" {
  value = aws_rds_cluster.this.reader_endpoint
}

output "certificate_arn" {
  value = aws_acm_certificate_validation.app.certificate_arn
}

output "kubeconfig_command" {
  value = "aws eks update-kubeconfig --region ${local.region} --name ${module.eks.cluster_name}"
}
