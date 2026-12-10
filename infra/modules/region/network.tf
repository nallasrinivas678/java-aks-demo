# VPC across 3 AZs:
#   public   subnets: the internet-facing ALB and NAT gateway
#   private  subnets: EKS nodes and pods (outbound internet via NAT)
#   database subnets: Aurora (no internet route at all)
module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.0"

  name = local.cluster_name
  cidr = var.vpc_cidr
  azs  = local.azs

  private_subnets  = [for i in range(3) : cidrsubnet(var.vpc_cidr, 4, i)]      # /20 each, room for many pod IPs
  public_subnets   = [for i in range(3) : cidrsubnet(var.vpc_cidr, 8, 48 + i)] # /24
  database_subnets = [for i in range(3) : cidrsubnet(var.vpc_cidr, 8, 52 + i)] # /24

  enable_nat_gateway     = true
  single_nat_gateway     = var.single_nat_gateway
  one_nat_gateway_per_az = !var.single_nat_gateway

  enable_dns_hostnames         = true
  create_database_subnet_group = true

  # Tags the AWS Load Balancer Controller uses to find where to put load balancers.
  public_subnet_tags = {
    "kubernetes.io/role/elb" = 1
  }
  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = 1
  }
}
