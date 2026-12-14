variable "project" {
  description = "Short name used as a prefix for every resource."
  type        = string
  default     = "java-aks-demo"
}

variable "github_repository" {
  description = "GitHub repository allowed to assume the CI roles, as owner/name."
  type        = string
  default     = "nallasrinivas678/java-aks-demo"
}

variable "primary_region" {
  type    = string
  default = "us-east-1"
}

variable "secondary_region" {
  type    = string
  default = "us-west-2"
}
