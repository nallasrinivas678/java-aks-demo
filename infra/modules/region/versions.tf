# One region's worth of infrastructure. Instantiated twice (live/us-east-1 and
# live/us-west-2) with different inputs: same code, so both regions are built
# identically, which is what makes failing over to the secondary predictable.
terraform {
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  account_id   = data.aws_caller_identity.current.account_id
  region       = data.aws_region.current.region
  cluster_name = "${var.project}-${local.region}"
  azs          = slice(data.aws_availability_zones.available.names, 0, 3)
}
