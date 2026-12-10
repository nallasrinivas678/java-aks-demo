variable "project" {
  type = string
}

variable "is_primary" {
  description = "true for the region that initially holds the Aurora writer."
  type        = bool
}

# --- network -----------------------------------------------------------------

variable "vpc_cidr" {
  description = "Must not overlap with peer_vpc_cidr (the VPCs are peered)."
  type        = string
}

variable "peer_vpc_cidr" {
  description = "CIDR of the other region's VPC, allowed to reach this region's database."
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

variable "global_cluster_id" {
  type = string
}

variable "aurora_engine_version" {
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
  description = "Aurora global databases need memory-optimized (db.r*) classes."
  type        = string
  default     = "db.r6g.large"
}

variable "db_instance_count" {
  description = "Instances in this region's cluster. 1 is enough for the POC; 2+ (multi-AZ) for production."
  type        = number
  default     = 1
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
