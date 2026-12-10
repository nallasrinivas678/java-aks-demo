# This region's member of the Aurora Global Database.
#   primary   region: the writer cluster, created with the master credentials
#   secondary region: a read-only cluster that replicates from the primary

resource "aws_kms_key" "rds" {
  # An encrypted global database needs a KMS key in EACH region.
  description             = "${local.cluster_name} Aurora storage encryption"
  deletion_window_in_days = 7
  enable_key_rotation     = true
}

resource "aws_security_group" "db" {
  name        = "${local.cluster_name}-aurora"
  description = "Aurora PostgreSQL access"
  vpc_id      = module.vpc.vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "db_from_eks_nodes" {
  security_group_id            = aws_security_group.db.id
  description                  = "Postgres from EKS nodes/pods in this region"
  referenced_security_group_id = module.eks.node_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

resource "aws_vpc_security_group_ingress_rule" "db_from_peer_region" {
  security_group_id = aws_security_group.db.id
  description       = "Postgres from the other region's VPC (over VPC peering)"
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

resource "aws_rds_cluster" "this" {
  cluster_identifier        = local.cluster_name
  global_cluster_identifier = var.global_cluster_id
  engine                    = "aurora-postgresql"
  engine_version            = var.aurora_engine_version
  engine_lifecycle_support  = "open-source-rds-extended-support-disabled"

  # Only the primary is created with credentials/DB name; the secondary inherits them.
  database_name              = var.is_primary ? var.db_name : null
  master_username            = var.is_primary ? var.db_username : null
  master_password_wo         = var.is_primary ? local.db_password : null
  master_password_wo_version = var.is_primary ? var.db_password_version : null

  db_subnet_group_name   = module.vpc.database_subnet_group_name
  vpc_security_group_ids = [aws_security_group.db.id]

  storage_encrypted = true
  kms_key_id        = aws_kms_key.rds.arn

  backup_retention_period         = 7
  copy_tags_to_snapshot           = true
  enabled_cloudwatch_logs_exports = ["postgresql"]
  apply_immediately               = true

  # POC settings so `terraform destroy` works. Production: keep a final snapshot
  # and deletion protection on.
  skip_final_snapshot = true
  deletion_protection = var.deletion_protection

  lifecycle {
    # After a switchover/failover AWS changes which cluster is the writer.
    # These attributes then differ from the code; ignoring them stops
    # Terraform from trying to "fix" (i.e. recreate) the database.
    ignore_changes = [replication_source_identifier, database_name, master_username]
  }
}

resource "aws_rds_cluster_instance" "this" {
  count = var.db_instance_count

  identifier           = "${local.cluster_name}-${count.index + 1}"
  cluster_identifier   = aws_rds_cluster.this.id
  instance_class       = var.db_instance_class
  engine               = aws_rds_cluster.this.engine
  engine_version       = aws_rds_cluster.this.engine_version
  db_subnet_group_name = module.vpc.database_subnet_group_name

  # Minor upgrades of a global database must be coordinated across regions,
  # so don't let each region upgrade on its own.
  auto_minor_version_upgrade = false
}
