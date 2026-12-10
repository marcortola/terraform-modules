# The backend and encryption blocks of docs/state-backend.md, as every root copies them. CI
# validates and tests this root without its backend; it holds no real account or bucket.
terraform {
  required_version = ">= 1.10.0"

  backend "s3" {
    bucket = "example-tfstate"
    key    = "r2-root/terraform.tfstate"
    region = "auto"
    endpoints = {
      s3 = "https://0123456789abcdef0123456789abcdef.eu.r2.cloudflarestorage.com"
    }
    use_lockfile                = true
    use_path_style              = true
    skip_credentials_validation = true
    skip_region_validation      = true
    skip_requesting_account_id  = true
    skip_metadata_api_check     = true
    skip_s3_checksum            = true
  }

  encryption {
    key_provider "pbkdf2" "state" {
      passphrase = var.state_passphrase
    }

    method "aes_gcm" "state" {
      keys = key_provider.pbkdf2.state
    }

    state {
      method   = method.aes_gcm.state
      enforced = true
    }

    plan {
      method   = method.aes_gcm.state
      enforced = true
    }
  }
}

variable "state_passphrase" {
  description = "State and plan encryption passphrase, from TF_VAR_state_passphrase (16 characters or more)"
  type        = string
  sensitive   = true
}
