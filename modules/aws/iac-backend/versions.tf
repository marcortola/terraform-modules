terraform {
  # The roots that use this module lock their state with OpenTofu's native S3 lockfile
  # (use_lockfile), added in OpenTofu v1.10.0; the module and its tests target OpenTofu.
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source = "hashicorp/aws"
      # Major 6 is current (6.75.0 on 2026-12-10); a new major may change these resources'
      # arguments, so it is taken only after reading its upgrade guide.
      version = "~> 6.0"
    }
  }
}
