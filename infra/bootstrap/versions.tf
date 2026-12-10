# Bootstrap stack: applied ONCE, from your laptop, with LOCAL state.
# It creates what every other stack needs before it can run:
#   - the S3 bucket that holds Terraform state (chicken-and-egg: it can't store its own state there)
#   - GitHub's OIDC identity provider + the IAM roles GitHub Actions assumes (no AWS keys in GitHub)
terraform {
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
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
  account_id = data.aws_caller_identity.current.account_id
  tags = {
    Project   = var.project
    ManagedBy = "terraform"
    Stack     = "bootstrap"
  }
}
