provider "aws" {
  default_tags {
    tags = {
      "stack-id" = var.name
      "project"  = "llmgateway"
    }
  }
}

terraform {
  required_version = ">= 1.13"

  # S3-native state locking. Bucket, key and region come from backend.hcl.
  backend "s3" {
    use_lockfile = true
  }

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
  }
}