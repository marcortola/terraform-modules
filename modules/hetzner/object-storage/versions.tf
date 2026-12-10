terraform {
  # Every module here targets OpenTofu v1.10.0 or later, the release that added the native
  # S3 lockfile (use_lockfile) the roots' state backends rely on (docs/state-backend.md).
  required_version = ">= 1.10.0"

  required_providers {
    minio = {
      source = "aminueza/minio"
      # 3.44.0 made s3_compat_mode (main.tf) cover bucket policies and match only real
      # unsupported answers; earlier releases apply it to CORS alone, by loose error text.
      version = "~> 3.44"
    }
  }
}
