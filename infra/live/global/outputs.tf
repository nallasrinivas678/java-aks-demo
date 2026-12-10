output "ecr_repository_url" {
  value = aws_ecr_repository.app.repository_url
}

output "global_cluster_id" {
  value = aws_rds_global_cluster.this.id
}

output "aurora_engine_version" {
  value = var.aurora_engine_version
}

output "db_name" {
  value = var.db_name
}

output "db_username" {
  value = var.db_username
}

output "db_secret_name" {
  value = aws_secretsmanager_secret.db.name
}

output "db_password_version" {
  value = var.db_password_version
}

output "hosted_zone_id" {
  value = local.zone_id
}

output "name_servers" {
  description = "If create_hosted_zone = true, set these as the NS records at your domain registrar."
  value       = local.name_servers
}

output "app_hostname" {
  value = "${var.app_subdomain}.${var.domain_name}"
}

output "global_writer_endpoint" {
  description = "Always points at the current writer region. The deploy workflow looks it up live, so it is never stale."
  value       = aws_rds_global_cluster.this.endpoint
}
