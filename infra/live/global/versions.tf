# Global stack: things that span both regions, applied BEFORE the regional stacks.
#   - ECR repository (+ replication to the secondary region)
#   - Aurora global cluster "container" (the regional clusters join it)
#   - DB credentials secret (+ replica in the secondary region)
#   - Route 53 hosted zone for your domain
terraform {
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Partial backend config: the bucket name contains your account id, so it is
  # passed at init time:  terraform init -backend-config="bucket=<state bucket>"
  backend "s3" {
    key          = "global/terraform.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true # S3-native state locking (no DynamoDB table needed)
  }
}

provider "aws" {
  region = var.primary_region
  default_tags {
    tags = local.tags
  }
}

provider "aws" {
  alias  = "secondary"
  region = var.secondary_region
  default_tags {
    tags = local.tags
  }
}

data "aws_caller_identity" "current" {}

locals {
  tags = {
    Project   = var.project
    ManagedBy = "terraform"
    Stack     = "global"
  }
}
