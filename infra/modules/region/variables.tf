variable "project" {
  type = string
}

variable "is_primary" {
  description = "true for the region that hosts the database (only one region has one)."
  type        = bool
}

# --- network -----------------------------------------------------------------

variable "vpc_cidr" {
  description = "Must not overlap with peer_vpc_cidr (the VPCs are peered)."
  type        = string
}

variable "peer_vpc_cidr" {
  description = "CIDR of the other region's VPC. The standby region's pods reach the database over peering."
  type        = string
}

variable "single_nat_gateway" {
  description = "true = one NAT for the whole VPC (cheap, POC). false = one per AZ (production)."
  type        = bool
  default     = true
}

# --- EKS -----------------------------------------------------------------------

variable "kubernetes_version" {
  description = "EKS Kubernetes version. Check supported ones: aws eks describe-cluster-versions"
  type        = string
  default     = "1.34"
}

variable "node_instance_types" {
  type    = list(string)
  default = ["t3.medium"]
}

variable "node_min_size" {
  type = number
}

variable "node_desired_size" {
  type = number
}

variable "node_max_size" {
  type = number
}

variable "cluster_admin_principal_arns" {
  description = "Extra IAM principals (e.g. your own IAM user/SSO role) to make cluster admins."
  type        = list(string)
  default     = []
}

variable "app_namespace" {
  type    = string
  default = "java-aks-demo"
}

# --- database ------------------------------------------------------------------

variable "postgres_engine_version" {
  type = string
}

variable "db_name" {
  type = string
}

variable "db_username" {
  type = string
}

variable "db_secret_name" {
  type = string
}

variable "db_password_version" {
  type = number
}

variable "db_instance_class" {
  type    = string
  default = "db.t4g.micro" # ~$0.016/h; plenty for a POC
}

variable "db_allocated_storage_gb" {
  type    = number
  default = 20
}

variable "db_multi_az" {
  description = <<-EOT
    true = a synchronous standby in a second AZ of the same region with automatic
    failover (protects against an AZ outage, roughly doubles the DB cost).
    This is NOT cross-region failover.
  EOT
  type        = bool
  default     = false
}

variable "deletion_protection" {
  type    = bool
  default = false
}

# --- DNS / TLS -----------------------------------------------------------------

variable "hosted_zone_id" {
  type = string
}

variable "app_hostname" {
  description = "e.g. api.example.com. Each region gets its own ACM certificate for it (ACM is regional)."
  type        = string
}
