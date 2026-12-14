locals {
  # Roles created by infra/bootstrap. Names are deterministic, so no remote state needed.
  deploy_role_arn = "arn:aws:iam::${local.account_id}:role/${var.project}-gh-deploy"
  dr_role_arn     = "arn:aws:iam::${local.account_id}:role/${var.project}-gh-dr"

  admin_access_entries = {
    for i, arn in concat([local.deploy_role_arn], var.cluster_admin_principal_arns) :
    "admin-${i}" => {
      principal_arn = arn
      policy_associations = {
        admin = {
          policy_arn   = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
          access_scope = { type = "cluster" }
        }
      }
    }
  }
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.0"

  name               = local.cluster_name
  kubernetes_version = var.kubernetes_version

  # Public API endpoint so GitHub-hosted runners can deploy. Production would use
  # a private endpoint + self-hosted runners in the VPC, or GitOps (Argo CD).
  endpoint_public_access = true

  vpc_id                   = module.vpc.vpc_id
  subnet_ids               = module.vpc.private_subnets
  control_plane_subnet_ids = module.vpc.private_subnets

  # Pods get AWS permissions through EKS Pod Identity (see pod_identity.tf),
  # so the older IRSA OIDC provider isn't needed.
  enable_irsa = false

  addons = {
    vpc-cni                = { before_compute = true }
    eks-pod-identity-agent = { before_compute = true }
    coredns                = {}
    kube-proxy             = {}
  }

  eks_managed_node_groups = {
    default = {
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = var.node_instance_types
      min_size       = var.node_min_size
      desired_size   = var.node_desired_size
      max_size       = var.node_max_size
    }
  }

  # Access entries: the EKS API way to say "this IAM principal may use the
  # cluster, with this policy" (replaces hand-editing the aws-auth ConfigMap).
  enable_cluster_creator_admin_permissions = true
  access_entries = merge(local.admin_access_entries, {
    # The DR workflow may only scale/edit things in the app's namespace.
    dr = {
      principal_arn = local.dr_role_arn
      policy_associations = {
        edit = {
          policy_arn = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSEditPolicy"
          access_scope = {
            type       = "namespace"
            namespaces = [var.app_namespace]
          }
        }
      }
    }
  })
}
