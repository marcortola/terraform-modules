# Tests that ssh_keys, which the Hetzner API does not return and an import therefore
# leaves out of state, never forces a replacement. Needs OpenTofu 1.8+ for mock_provider.

mock_provider "hcloud" {
  # hcloud_server.firewall_ids takes numbers, and the ID OpenTofu generates for a mocked
  # resource is a random string; a numeric firewall ID keeps the plan valid.
  mock_resource "hcloud_firewall" {
    defaults = {
      id = "1"
    }
  }
}

mock_provider "cloudinit" {}

variables {
  name       = "test"
  type       = "cx22"
  network_id = "1"
  ssh_key_resource = {
    id         = "1"
    public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKeyOnly test"
  }
}

run "create_with_the_first_key" {
  assert {
    condition     = hcloud_server.server[0].ssh_keys == tolist(["1"])
    error_message = "A new server must be created with ssh_key_resource's key."
  }
}

# Stands in for an imported server: the configured key differs from the one in state.
run "different_key_plans_no_change" {
  command = plan

  variables {
    ssh_key_resource = {
      id         = "2"
      public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOtherKeyOnly test"
    }
  }

  assert {
    condition     = hcloud_server.server[0].ssh_keys == tolist(["1"])
    error_message = "ssh_keys must stay as in state, so a server whose state differs plans no replacement."
  }
}
