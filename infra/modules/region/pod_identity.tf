# EKS Pod Identity: a Kubernetes ServiceAccount is mapped to an IAM role, and
# the eks-pod-identity-agent hands pods using that ServiceAccount temporary
# credentials. No AWS keys in the cluster.

# AWS Load Balancer Controller: turns our Ingress into an ALB.
module "lb_controller_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "~> 2.0"

  name                            = "${local.cluster_name}-lb-controller"
  attach_aws_lb_controller_policy = true

  associations = {
    this = {
      cluster_name    = module.eks.cluster_name
      namespace       = "kube-system"
      service_account = "aws-load-balancer-controller"
    }
  }
}

# External Secrets Operator: copies the DB secret from Secrets Manager (this
# region's copy) into a Kubernetes Secret the app reads as env vars.
module "external_secrets_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "~> 2.0"

  name                                  = "${local.cluster_name}-external-secrets"
  attach_external_secrets_policy        = true
  external_secrets_create_permission    = false
  external_secrets_secrets_manager_arns = ["arn:aws:secretsmanager:${local.region}:${local.account_id}:secret:${var.project}/*"]

  associations = {
    this = {
      cluster_name    = module.eks.cluster_name
      namespace       = "external-secrets"
      service_account = "external-secrets"
    }
  }
}
