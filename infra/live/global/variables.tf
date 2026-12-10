variable "project" {
  type    = string
  default = "java-aks-demo"
}

variable "primary_region" {
  type    = string
  default = "us-east-1"
}

variable "secondary_region" {
  type    = string
  default = "us-west-2"
}

variable "domain_name" {
  description = "Your domain, e.g. example.com. The app is served at <app_subdomain>.<domain_name>."
  type        = string
}

variable "app_subdomain" {
  type    = string
  default = "api"
}

variable "create_hosted_zone" {
  description = <<-EOT
    true  = create a new Route 53 hosted zone for domain_name (then point your
            registrar's NS records at the name_servers output).
    false = use an existing Route 53 hosted zone (e.g. domain registered with Route 53).
  EOT
  type        = bool
  default     = false
}

variable "aurora_engine_version" {
  description = <<-EOT
    Aurora PostgreSQL version. Must support global databases. List valid ones with:
    aws rds describe-db-engine-versions --engine aurora-postgresql \
      --query "DBEngineVersions[?SupportsGlobalDatabases].EngineVersion"
  EOT
  type        = string
  default     = "16.9"
}

variable "db_name" {
  type    = string
  default = "items"
}

variable "db_username" {
  type    = string
  default = "app"
}

variable "db_password_version" {
  description = "Bump to generate and store a new DB password (the primary cluster picks it up on its next apply)."
  type        = number
  default     = 1
}

variable "deletion_protection" {
  description = "Keep false for the POC so `terraform destroy` works. true in production."
  type        = bool
  default     = false
}
