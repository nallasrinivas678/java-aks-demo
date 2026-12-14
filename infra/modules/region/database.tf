# ---------------------------------------------------------------------------
# One Amazon RDS for PostgreSQL instance, in the PRIMARY region only.
#
# There is no replica and no cross-region failover (a deliberate scope choice).
# The standby region's pods connect to this instance over VPC peering, so the
# standby keeps working while us-east-1 is healthy, but if us-east-1 itself is
# lost the data is lost with it (apart from RDS automated backups in that region).
# ---------------------------------------------------------------------------

resource "aws_security_group" "db" {
  count = var.is_primary ? 1 : 0

  name        = "${local.cluster_name}-rds"
  description = "RDS PostgreSQL access"
  vpc_id      = module.vpc.vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "db_from_eks_nodes" {
  count = var.is_primary ? 1 : 0

  security_group_id            = aws_security_group.db[0].id
  description                  = "Postgres from EKS nodes/pods in this region"
  referenced_security_group_id = module.eks.node_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

resource "aws_vpc_security_group_ingress_rule" "db_from_peer_region" {
  count = var.is_primary ? 1 : 0

  security_group_id = aws_security_group.db[0].id
  description       = "Postgres from the standby region's VPC (over VPC peering)"
  cidr_ipv4         = var.peer_vpc_cidr
  ip_protocol       = "tcp"
  from_port         = 5432
  to_port           = 5432
}

# The password is read through an EPHEMERAL resource and passed through a
# WRITE-ONLY argument: it is sent to AWS but never saved in state or plans.
ephemeral "aws_secretsmanager_secret_version" "db" {
  count     = var.is_primary ? 1 : 0
  secret_id = var.db_secret_name
}

locals {
  db_password = try(jsondecode(one(ephemeral.aws_secretsmanager_secret_version.db[*].secret_string)).password, null)
}

resource "aws_db_instance" "this" {
  count = var.is_primary ? 1 : 0

  identifier     = local.cluster_name
  engine         = "postgres"
  engine_version = var.postgres_engine_version
  instance_class = var.db_instance_class

  allocated_storage     = var.db_allocated_storage_gb
  max_allocated_storage = var.db_allocated_storage_gb * 5 # storage autoscaling ceiling
  storage_type          = "gp3"
  storage_encrypted     = true

  db_name                    = var.db_name
  username                   = var.db_username
  password_wo                = local.db_password
  password_wo_version        = var.db_password_version
  db_subnet_group_name       = module.vpc.database_subnet_group_name
  vpc_security_group_ids     = [aws_security_group.db[0].id]
  publicly_accessible        = false
  multi_az                   = var.db_multi_az
  auto_minor_version_upgrade = true

  backup_retention_period         = 7
  copy_tags_to_snapshot           = true
  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]
  apply_immediately               = true

  # POC settings so `terraform destroy` works. Production: take a final
  # snapshot and turn deletion protection on.
  skip_final_snapshot = true
  deletion_protection = var.deletion_protection

  lifecycle {
    # "16" means "latest 16.x": AWS applies minor upgrades itself, which would
    # otherwise show up as drift on every plan.
    ignore_changes = [engine_version]
  }
}
