# Plan-only tests for the documented root. tofu test keeps state in memory and ignores the
# backend, but the encryption block still needs its passphrase: every root's tests set a dummy
# one of 16 characters or more. The github provider is mocked, so no credential is needed.

mock_provider "github" {}

variables {
  state_passphrase = "dummy-passphrase-for-tofu-test"
  github_owner     = "example-owner"
  repository       = "example-app"
  environment      = "production"
  web_server_ips   = ["192.0.2.10", "192.0.2.11"]

  # tofu test cannot plan an import against a mocked provider.
  imported_variables = []
}

run "deploy_variables_are_comma_joined_with_pinned_host_keys" {
  command = plan

  assert {
    condition     = github_actions_environment_variable.deploy["WEB_SERVER_IPS"].value == "192.0.2.10,192.0.2.11"
    error_message = "WEB_SERVER_IPS must list the addresses comma-separated."
  }

  assert {
    condition = github_actions_environment_variable.deploy["KNOWN_HOSTS"].value == join("\n", [
      "[192.0.2.10]:937 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFixtureHostKeyOnlyNotARealKeyAAAAAAAAAAAAA",
      "[192.0.2.10]:937 ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYFixtureHostKeyOnlyNotARealKeyCCC",
      "[192.0.2.11]:937 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFixtureHostKeyOnlyNotARealKeyBBBBBBBBBBBBB",
    ])
    error_message = "KNOWN_HOSTS must pin each address on port 937 to its committed key."
  }

  assert {
    condition     = github_actions_environment_variable.deploy["KNOWN_HOSTS"].environment == "production"
    error_message = "The variables must be written to the deploy job's environment."
  }
}

run "address_without_a_committed_host_key_is_refused" {
  command = plan

  variables {
    web_server_ips = ["192.0.2.10", "192.0.2.99"]
  }

  expect_failures = [github_actions_environment_variable.deploy]
}
