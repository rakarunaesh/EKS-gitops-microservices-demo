terraform {


    backend "s3" {
    bucket       = "gitops-eks-actions-infra-010728188896-ap-south-1-an"
    key          = "production/eks/terraform.tfstate"
    region       = "ap-south-1"
    encrypt      = true
    use_lockfile = true
  }
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.59.0"
    }
  }
}






provider "aws" {
  region = "ap-south-1"
}

