# ---------------------------------------------------------------------------
# Route 53 failover routing: api.<domain> answers with the us-east-1 ALB while
# its health check passes, otherwise with the us-west-2 ALB.
#
# Apply this stack AFTER the app has been deployed to both regions: the ALBs
# are created by the AWS Load Balancer Controller from the app's Ingress (named
# "java-aks-demo" via an annotation), so they don't exist before the first deploy.
#
# How fast does traffic move? health check interval (10s) x failure threshold
# (3) = ~30s to mark unhealthy, plus the record TTL (alias records use the
# ALB's 60s TTL), plus however long clients cache DNS.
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
    key          = "dns/terraform.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}

locals {
  tags = {
    Project   = "java-aks-demo"
    ManagedBy = "terraform"
    Stack     = "dns"
  }

  regions = {
    "us-east-1" = { failover = "PRIMARY" }
    "us-west-2" = { failover = "SECONDARY" }
  }
}

provider "aws" {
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

variable "alb_name" {
  description = "Must match the alb.ingress.kubernetes.io/load-balancer-name annotation in the Helm chart."
  type        = string
  default     = "java-aks-demo"
}

data "terraform_remote_state" "global" {
  backend = "s3"
  config = {
    bucket = var.state_bucket
    key    = "global/terraform.tfstate"
    region = "us-east-1"
  }
}

data "aws_lb" "primary" {
  name = var.alb_name
}

data "aws_lb" "secondary" {
  provider = aws.secondary
  name     = var.alb_name
}

locals {
  global = data.terraform_remote_state.global.outputs
  albs = {
    "us-east-1" = data.aws_lb.primary
    "us-west-2" = data.aws_lb.secondary
  }
}

# Health checks run from Route 53 checkers around the world against each
# region's ALB. The readiness endpoint includes the DB check, so "app up but
# can't reach the database" also counts as unhealthy.
resource "aws_route53_health_check" "app" {
  for_each = local.regions

  type              = "HTTPS"
  fqdn              = local.albs[each.key].dns_name
  port              = 443
  resource_path     = "/actuator/health/readiness"
  enable_sni        = true
  request_interval  = 10
  failure_threshold = 3

  tags = { Name = "java-aks-demo-${each.key}" }
}

resource "aws_route53_record" "app" {
  for_each = local.regions

  zone_id        = local.global.hosted_zone_id
  name           = local.global.app_hostname
  type           = "A"
  set_identifier = each.key

  failover_routing_policy {
    type = each.value.failover
  }

  health_check_id = aws_route53_health_check.app[each.key].id

  alias {
    name                   = local.albs[each.key].dns_name
    zone_id                = local.albs[each.key].zone_id
    evaluate_target_health = true
  }
}

# Per-region names, handy for testing one region directly during drills.
resource "aws_route53_record" "regional" {
  for_each = local.regions

  zone_id = local.global.hosted_zone_id
  name    = "${each.key}.${local.global.app_hostname}"
  type    = "A"

  alias {
    name                   = local.albs[each.key].dns_name
    zone_id                = local.albs[each.key].zone_id
    evaluate_target_health = true
  }
}

output "health_check_ids" {
  value = { for k, hc in aws_route53_health_check.app : k => hc.id }
}

output "app_url" {
  value = "https://${local.global.app_hostname}"
}
