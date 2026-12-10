# Tests that the API token is optional. Needs OpenTofu 1.8+ for mock_provider.

mock_provider "cloudflare" {
  mock_data "cloudflare_zones" {
    defaults = {
      zones = [{ id = "zone-id", name = "example.com" }]
    }
  }
}

variables {
  name = "test"
  zone = "example.com"
  rules = {
    www = { source_host = "www", target_url = "https://example.org" }
  }
}

run "token_omitted_reads_the_environment" {
  command = plan

  assert {
    condition     = var.token == null
    error_message = "token must default to null so the provider reads CLOUDFLARE_API_TOKEN."
  }

  assert {
    condition     = cloudflare_ruleset.redirects.zone_id == "zone-id"
    error_message = "The ruleset must still be planned on the looked-up zone."
  }
}

run "token_passed_still_plans" {
  command = plan

  variables {
    token = "test-token"
  }

  assert {
    condition     = cloudflare_ruleset.redirects.name == "test-redirects"
    error_message = "A root that passes token must keep planning as before."
  }
}
