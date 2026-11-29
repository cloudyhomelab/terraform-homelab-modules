locals {

  user_cloud_init_path = (
    var.user_cloud_init_file != null ? var.user_cloud_init_file : "${path.module}/user-cloud-init-config.yml"
  )

  network_cloud_init_path = (
    var.network_cloud_init_file != null ? var.network_cloud_init_file :
    (
      var.config.dhcp ?
      "${path.module}/network-dhcp-cloud-init-config.yml" :
      "${path.module}/network-static-cloud-init-config.yml"
    )
  )

  fqdn = "${var.config.name}.${var.config.searchdomain}"
  tags = toset(
    concat(
      ["packer-debian"],
      tolist(try(var.config.tags, []))
    )
  )

  # The guest agent may not have reported an address yet; null instead of failing the apply.
  agent_ipv4 = try(
    flatten([
      for idx, name in proxmox_virtual_environment_vm.this.network_interface_names :
      proxmox_virtual_environment_vm.this.ipv4_addresses[idx] if startswith(name, "en")
    ])[0],
    null
  )
  vm_ip = var.config.dhcp ? local.agent_ipv4 : try(split("/", var.config.ip4_address_cidr)[0], null)

  image_is_import = var.image.content_type == "import"
}

data "keycloak_realm" "this" {
  realm = var.ca_sso_realm
}

resource "keycloak_openid_client" "this" {
  realm_id                 = data.keycloak_realm.this.id
  client_id                = local.fqdn
  name                     = local.fqdn
  enabled                  = true
  access_type              = "CONFIDENTIAL"
  service_accounts_enabled = true
}

resource "proxmox_virtual_environment_file" "user_data_cloud_config" {
  content_type = "snippets"
  datastore_id = "local"
  node_name    = var.config.node

  source_raw {
    data = templatefile(local.user_cloud_init_path, {
      config               = var.config,
      tags                 = local.tags,
      fqdn                 = local.fqdn
      ca_server_url        = var.ca_server_url
      ca_sso_client_id     = keycloak_openid_client.this.client_id
      ca_sso_client_secret = keycloak_openid_client.this.client_secret
      ca_sso_token_url     = var.ca_sso_token_url
      age_secret           = var.age_secret
    })
    file_name = "${var.config.name}-user-data-cloud-config.yaml"
  }
}

resource "proxmox_virtual_environment_file" "network_cloud_config" {
  content_type = "snippets"
  datastore_id = "local"
  node_name    = var.config.node

  source_raw {
    data = templatefile(local.network_cloud_init_path, {
      config = var.config,
    })
    file_name = "${var.config.name}-network-data-cloud-config.yaml"
  }
}

data "proxmox_file" "this" {
  node_name    = var.config.node
  datastore_id = var.image.datastore_id
  content_type = var.image.content_type
  file_name    = var.image.file_name
}

# import_from is ignored after creation; this makes any image change recreate the VM.
resource "terraform_data" "image" {
  input = data.proxmox_file.this.id
}

resource "proxmox_virtual_environment_vm" "this" {
  node_name = var.config.node

  vm_id       = var.config.vmid
  name        = var.config.name
  description = var.config.description
  tags        = local.tags

  bios = var.config.bios

  agent {
    enabled = true
    timeout = var.config.guest_agent_timeout

    wait_for_ip {
      ipv4 = true
    }
  }

  keyboard_layout = var.config.keyboard_layout

  operating_system {
    type = "l26"
  }

  cpu {
    cores = var.config.cores
    type  = var.config.cpu
  }

  memory {
    dedicated = var.config.memory
    floating  = var.config.memory
  }

  serial_device {
    device = "socket"
  }

  scsi_hardware = "virtio-scsi-single"

  dynamic "efi_disk" {
    for_each = var.config.bios == "ovmf" ? [1] : []
    content {
      datastore_id = "local-lvm"
      file_format  = "raw"
      type         = "4m"
    }
  }

  disk {
    datastore_id = "local-lvm"
    file_id      = local.image_is_import ? null : data.proxmox_file.this.id
    import_from  = local.image_is_import ? data.proxmox_file.this.id : null
    interface    = "scsi0"
    iothread     = true
    discard      = "on"
    size         = var.config.disk_size
  }

  initialization {
    user_data_file_id    = proxmox_virtual_environment_file.user_data_cloud_config.id
    network_data_file_id = proxmox_virtual_environment_file.network_cloud_config.id
  }

  network_device {
    bridge = var.config.bridge
  }

  smbios {
    serial = "ds=nocloud-net;h=${var.config.name}"
  }

  on_boot             = var.config.on_boot
  stop_on_destroy     = var.config.stop_on_destroy
  timeout_shutdown_vm = var.config.timeout_shutdown_vm

  startup {
    order      = var.config.startup.order
    up_delay   = var.config.startup.up_delay
    down_delay = coalesce(var.config.startup.down_delay, var.config.timeout_shutdown_vm)
  }

  lifecycle {
    replace_triggered_by = [terraform_data.image]
  }
}

# A static IP is known at plan, so without depends_on the read would run before the VM exists.
# Retries cover connection errors and 5xx only; any other non-200 fails the postcondition at once.
data "http" "ready" {
  count      = var.config.ready_check ? 1 : 0
  depends_on = [proxmox_virtual_environment_vm.this]

  url                = "http://${local.vm_ip}:${var.config.ready_port}/"
  request_timeout_ms = var.config.ready_timeout_ms

  retry {
    attempts     = var.config.ready_attempts
    min_delay_ms = var.config.ready_interval_ms
    max_delay_ms = var.config.ready_interval_ms
  }

  lifecycle {
    precondition {
      condition     = local.vm_ip != null
      error_message = "The guest agent reported no IPv4 address for ${var.config.name}; cannot run the readiness check."
    }

    postcondition {
      condition     = self.status_code == 200
      error_message = "${self.url} returned ${self.status_code}: ${self.response_body}"
    }
  }
}


# One call per mode: OpenTofu orders by every reference, including the unused
# branch of a conditional, so a single call would make static records wait for the VM.
module "dns_static" {
  source = "../cloudyhome-dns-record"
  count  = var.config.create_dns_record && !var.config.dhcp ? 1 : 0

  config = {
    name         = var.config.name
    zone         = var.config.searchdomain
    ipv4         = split("/", var.config.ip4_address_cidr)[0]
    reverse_zone = var.config.reverse_zone
  }
}

module "dns_dhcp" {
  source = "../cloudyhome-dns-record"
  count  = var.config.create_dns_record && var.config.dhcp ? 1 : 0

  config = {
    name         = var.config.name
    zone         = var.config.searchdomain
    ipv4         = local.agent_ipv4
    reverse_zone = var.config.reverse_zone
  }
}

moved {
  from = dns_a_record_set.this[0]
  to   = module.dns_static[0].dns_a_record_set.this
}

moved {
  from = dns_ptr_record.this[0]
  to   = module.dns_static[0].dns_ptr_record.this
}
