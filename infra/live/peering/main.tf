# ---------------------------------------------------------------------------
# Inter-region VPC peering between us-east-1 and us-west-2.
#
# Why: Aurora endpoints (including the global writer endpoint) resolve to
# PRIVATE IPs inside the writer region's VPC. The standby region's pods must
# reach the writer: for their readiness check today, and after a switchover the
# other way round. Peering gives private, encrypted, AWS-backbone connectivity.
# (Transit Gateway is the alternative once there are many VPCs.)
# ---------------------------------------------------------------------------
terraform {
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  backend "s3" {
    key          = "peering/terraform.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}

locals {
  tags = {
    Project   = "java-aks-demo"
    ManagedBy = "terraform"
    Stack     = "peering"
  }
}

provider "aws" {
  alias  = "primary"
  region = "us-east-1"
  default_tags {
    tags = local.tags
  }
}

provider "aws" {
  alias  = "secondary"
  region = "us-west-2"
  default_tags {
    tags = local.tags
  }
}

variable "state_bucket" {
  type = string
}

data "terraform_remote_state" "primary" {
  backend = "s3"
  config = {
    bucket = var.state_bucket
    key    = "us-east-1/terraform.tfstate"
    region = "us-east-1"
  }
}

data "terraform_remote_state" "secondary" {
  backend = "s3"
  config = {
    bucket = var.state_bucket
    key    = "us-west-2/terraform.tfstate"
    region = "us-east-1"
  }
}

locals {
  primary   = data.terraform_remote_state.primary.outputs
  secondary = data.terraform_remote_state.secondary.outputs
}

resource "aws_vpc_peering_connection" "this" {
  provider = aws.primary

  vpc_id      = local.primary.vpc_id
  peer_vpc_id = local.secondary.vpc_id
  peer_region = "us-west-2"

  tags = { Name = "java-aks-demo-us-east-1-to-us-west-2" }
}

resource "aws_vpc_peering_connection_accepter" "this" {
  provider = aws.secondary

  vpc_peering_connection_id = aws_vpc_peering_connection.this.id
  auto_accept               = true

  tags = { Name = "java-aks-demo-us-east-1-to-us-west-2" }
}

# Routes: private (and database) subnets in each VPC send the other VPC's CIDR
# through the peering connection.
resource "aws_route" "primary_to_secondary" {
  provider = aws.primary
  for_each = toset(local.primary.private_route_table_ids)

  route_table_id            = each.value
  destination_cidr_block    = local.secondary.vpc_cidr
  vpc_peering_connection_id = aws_vpc_peering_connection_accepter.this.id
}

resource "aws_route" "secondary_to_primary" {
  provider = aws.secondary
  for_each = toset(local.secondary.private_route_table_ids)

  route_table_id            = each.value
  destination_cidr_block    = local.primary.vpc_cidr
  vpc_peering_connection_id = aws_vpc_peering_connection_accepter.this.id
}
