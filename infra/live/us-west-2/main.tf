# Secondary (warm standby) region. Apply order: bootstrap -> global -> us-east-1 -> us-west-2 -> peering -> (deploy app) -> dns
terraform {
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Every stack's state lives in the same bucket (in us-east-1), each under its
  # own key. Separate state per region = a smaller blast radius, and the
  # secondary can be planned/applied without touching primary-region resources.
  backend "s3" {
    key          = "us-west-2/terraform.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}

provider "aws" {
  region = "us-west-2"
  default_tags {
    tags = {
      Project   = "java-aks-demo"
      ManagedBy = "terraform"
      Stack     = "us-west-2"
    }
  }
}

variable "state_bucket" {
  description = "Terraform state bucket (output of infra/bootstrap). Set via TF_VAR_state_bucket."
  type        = string
}

variable "cluster_admin_principal_arns" {
  description = "Your own IAM user/role ARN(s), if someone else (e.g. CI) created the cluster."
  type        = list(string)
  default     = []
}

# Read the global stack's outputs (global cluster id, secret name, zone...).
data "terraform_remote_state" "global" {
  backend = "s3"
  config = {
    bucket = var.state_bucket
    key    = "global/terraform.tfstate"
    region = "us-east-1"
  }
}

locals {
  global = data.terraform_remote_state.global.outputs
}

module "region" {
  source = "../../modules/region"

  project    = "java-aks-demo"
  is_primary = false

  vpc_cidr      = "10.20.0.0/16"
  peer_vpc_cidr = "10.10.0.0/16"

  node_min_size     = 1
  node_desired_size = 2
  node_max_size     = 4

  cluster_admin_principal_arns = var.cluster_admin_principal_arns

  global_cluster_id     = local.global.global_cluster_id
  aurora_engine_version = local.global.aurora_engine_version
  db_name               = local.global.db_name
  db_username           = local.global.db_username
  db_secret_name        = local.global.db_secret_name
  db_password_version   = local.global.db_password_version

  hosted_zone_id = local.global.hosted_zone_id
  app_hostname   = local.global.app_hostname
}

output "vpc_id" {
  value = module.region.vpc_id
}

output "vpc_cidr" {
  value = module.region.vpc_cidr
}

output "private_route_table_ids" {
  value = module.region.private_route_table_ids
}

output "cluster_name" {
  value = module.region.cluster_name
}

output "db_cluster_arn" {
  value = module.region.db_cluster_arn
}

output "kubeconfig_command" {
  value = module.region.kubeconfig_command
}
