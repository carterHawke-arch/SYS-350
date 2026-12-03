# main.tf: Phase 1, providers and student_name

terraform {
  required_providers {
    docker = {
      source  = "kreuzwerker/docker"
      version = "~> 3.0"
    }
    # NEW: writes ansible/inventory.ini (Phase 6)
    local = {
      source  = "hashicorp/local"
      version = "~> 2.5"
    }
  }
}

provider "docker" {
  # Local Docker daemon on the hypervisor host. No extra config needed.
}

variable "student_name" {
  type        = string
  description = "Your student identifier (e.g., jsmith, mgarcia)"

  validation {
    condition     = can(regex("^[a-z]{2,10}$", var.student_name))
    error_message = "Student name must be 2-10 lowercase letters."
  }
}

# main.tf: Phase 2, variables and locals

variable "services" {
  description = "Docker services on the host. Key = short name (gitea, wordpress)."
  type = map(object({
    image   = string
    network = string
    ports = optional(list(object({
      internal = number
      external = number
    })), [])
    env = optional(map(string), {})
  }))
  default = {}
}

# CHANGED: Windows guests are native KVM VMs now (not dockur containers).
# Profiles are win2025core (the DC) and win11 (the client); each VM pins an ip.
variable "vms" {
  description = "Windows KVM VMs. Key = <student_name>-<profile>."
  type = map(object({
    os          = string                 # "win2025core" or "win11"
    ip          = string                 # NEW: static address on windows_subnet
    rdp_port    = optional(number, 3389) # recorded for the shared-server port plan
    viewer_port = optional(number, 8006) # recorded for the shared-server port plan
    memory_mb   = optional(number)
    vcpu        = optional(number)
  }))
  default = {}

  validation {
    condition = alltrue([
      for v in values(var.vms) :
      contains(["win11", "win2025core"], v.os)
    ])
    error_message = "OS must be one of: win11, win2025core."
  }

  validation {
    condition     = length(distinct([for v in values(var.vms) : v.rdp_port])) == length(var.vms)
    error_message = "Each VM needs its own rdp_port, shared-server collision."
  }

  validation {
    condition     = length(distinct([for v in values(var.vms) : v.viewer_port])) == length(var.vms)
    error_message = "Each VM needs its own viewer_port, shared-server collision."
  }

  # NEW
  validation {
    condition     = length(distinct([for v in values(var.vms) : v.ip])) == length(var.vms)
    error_message = "Each VM needs its own ip."
  }
}

variable "networks" {
  description = "Docker network segments. Each becomes student_name-NAME-net"
  type        = list(string)
  default     = ["devops", "internal", "web"]
}

variable "bind_ip" {
  description = "Host address that published ports bind to. Hardening for shared servers: set 127.0.0.1 and reach RDP through an SSH tunnel so the network never sees RDP."
  type        = string
  default     = "0.0.0.0"
}

# NEW: the libvirt NAT network the Windows VMs share (one LAN, so AD works)
variable "windows_network" {
  type    = string
  default = "default"
}

variable "windows_subnet" {
  type    = string
  default = "192.168.122.0/24"
}

# NEW: explicit segment subnets, written into the inventory for the router lab
variable "network_subnets" {
  type    = map(string)
  default = {}
}

# NEW: companion Linux lab inputs. Empty here, so those inventory groups stay empty.
variable "linux_hosts" {
  type    = map(object({ login_port = number }))
  default = {}
}

variable "router" {
  type    = object({ login_port = number })
  default = null
}

# NEW: golden images and where each VM's overlay disk goes
variable "win_server_image_path" {
  type    = string
  default = "/opt/images/win2k25.qcow2"
}

variable "win11_image_path" {
  type    = string
  default = "/opt/images/win11.qcow2"
}

variable "disk_dir" {
  type    = string
  default = "/var/lib/libvirt/images"
}

locals {
  # CHANGED: per-OS defaults for KVM guests built from the golden images
  os_defaults = {
    win11 = {
      image      = var.win11_image_path
      memory_mb  = 4096
      vcpu       = 2
      os_variant = "win10"
      tpm        = true
      uefi       = true
    }
    win2025core = {
      image      = var.win_server_image_path
      memory_mb  = 2048
      vcpu       = 2
      os_variant = "win2k19"
      tpm        = false
      uefi       = false
    }
  }

  # Merged VM map: student overrides win, profile defaults fill the rest
  windows = { for name, cfg in var.vms : name => {
    os          = cfg.os
    ip          = cfg.ip
    image       = local.os_defaults[cfg.os].image
    memory_mb   = coalesce(cfg.memory_mb, local.os_defaults[cfg.os].memory_mb)
    vcpu        = coalesce(cfg.vcpu, local.os_defaults[cfg.os].vcpu)
    os_variant  = local.os_defaults[cfg.os].os_variant
    tpm         = local.os_defaults[cfg.os].tpm
    uefi        = local.os_defaults[cfg.os].uefi
    rdp_port    = cfg.rdp_port
    viewer_port = cfg.viewer_port
    mac         = format("52:54:00:%s:%s:%s", substr(md5(name), 0, 2), substr(md5(name), 2, 2), substr(md5(name), 4, 2))
  } }

  # NEW: helpers the Phase 6 inventory reads
  dc_key      = try([for k, v in var.vms : k if v.os == "win2025core"][0], "")
  client_key  = try([for k, v in var.vms : k if v.os == "win11"][0], "")
  dc_ip       = local.dc_key != "" ? local.windows[local.dc_key].ip : ""
  ad_subnet   = var.windows_subnet
  seg_subnets = var.network_subnets
  router_ips  = {}
}

# main.tf: Phase 3, Docker networks and service containers

resource "docker_network" "segment" {
  for_each = toset(var.networks)

  name   = "${var.student_name}-${each.value}-net"
  driver = "bridge"
}

resource "docker_container" "service" {
  for_each = var.services

  name  = "${var.student_name}-${each.key}"
  image = each.value.image

  networks_advanced {
    name = "${var.student_name}-${each.value.network}-net"
  }

  dynamic "ports" {
    for_each = each.value.ports
    content {
      internal = ports.value.internal
      external = ports.value.external
      ip       = var.bind_ip
      protocol = "tcp"
    }
  }

  env = [for k, v in each.value.env : "${k}=${v}"]

  restart = "unless-stopped"

  depends_on = [docker_network.segment]
}

# main.tf: Phase 4, Windows KVM VMs (CHANGED: replaces the dockur containers)

# NEW: the shared Windows LAN. Created only if missing; on destroy it is removed
# only when its name is student-prefixed, so a shared network is never deleted.
resource "terraform_data" "windows_net" {
  triggers_replace = [var.windows_network, var.windows_subnet]

  input = {
    name    = var.windows_network
    student = var.student_name
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -eo pipefail
      V="virsh -c qemu:///system"
      if $V net-info ${var.windows_network} >/dev/null 2>&1; then
        echo "network ${var.windows_network} already exists, reusing it"
      else
        printf '%s\n' "<network><name>${var.windows_network}</name><forward mode='nat'/><bridge name='vb-${var.student_name}' stp='on' delay='0'/><ip address='${cidrhost(var.windows_subnet, 1)}' netmask='${cidrnetmask(var.windows_subnet)}'><dhcp><range start='${cidrhost(var.windows_subnet, 100)}' end='${cidrhost(var.windows_subnet, 200)}'/></dhcp></ip></network>" > /tmp/${var.windows_network}.xml
        $V net-define /tmp/${var.windows_network}.xml
        $V net-autostart ${var.windows_network}
      fi
      $V net-start ${var.windows_network} >/dev/null 2>&1 || true
    EOT
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      V="virsh -c qemu:///system"
      if [[ "${self.input.name}" == "${self.input.student}"-* ]]; then
        $V net-destroy ${self.input.name} >/dev/null 2>&1 || true
        $V net-undefine ${self.input.name} >/dev/null 2>&1 || true
      fi
    EOT
  }
}

# NEW: one KVM guest per vms entry. The disk is a thin qcow2 overlay on the
# golden image, and a DHCP host reservation pins the guest to its static ip.
resource "terraform_data" "windows_vm" {
  for_each   = local.windows
  depends_on = [terraform_data.windows_net]

  triggers_replace = each.value

  input = {
    name    = each.key
    mac     = each.value.mac
    network = var.windows_network
    disk    = "${var.disk_dir}/${each.key}.qcow2"
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -eo pipefail
      V="virsh -c qemu:///system"
      if $V dominfo ${each.key} >/dev/null 2>&1; then
        echo "ERROR: VM ${each.key} already exists outside Terraform. Remove it first."
        exit 1
      fi
      $V net-update ${var.windows_network} delete ip-dhcp-host "<host mac='${each.value.mac}'/>" --live --config >/dev/null 2>&1 || true
      $V net-update ${var.windows_network} add ip-dhcp-host "<host mac='${each.value.mac}' name='${each.key}' ip='${each.value.ip}'/>" --live --config
      sudo qemu-img create -f qcow2 -F qcow2 -b ${each.value.image} ${var.disk_dir}/${each.key}.qcow2
      virt-install --connect qemu:///system \
        --name ${each.key} \
        --memory ${each.value.memory_mb} \
        --vcpus ${each.value.vcpu} \
        --machine q35 \
          ${each.value.uefi ? "--boot uefi" : ""} \
        --os-variant ${each.value.os_variant} \
        --import \
        --disk path=${var.disk_dir}/${each.key}.qcow2,format=qcow2,bus=sata \
        --network network=${var.windows_network},mac=${each.value.mac},model=e1000e \
        ${each.value.tpm ? "--tpm backend.type=emulator,backend.version=2.0,model=tpm-crb" : ""} \
        --graphics vnc,listen=127.0.0.1 \
        --video qxl \
        --noautoconsole
    EOT
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      V="virsh -c qemu:///system"
      $V destroy ${self.input.name} >/dev/null 2>&1 || true
      $V undefine ${self.input.name} --nvram --tpm >/dev/null 2>&1 || $V undefine ${self.input.name} --nvram >/dev/null 2>&1 || true
      sudo rm -f ${self.input.disk}
      $V net-update ${self.input.network} delete ip-dhcp-host "<host mac='${self.input.mac}'/>" --live --config >/dev/null 2>&1 || true
    EOT
  }
}

# main.tf: Phase 5, outputs

output "docker_services" {
  description = "Docker services deployed on the host"
  value = {
    for name, svc in var.services : name => {
      container = "${var.student_name}-${name}"
      image     = svc.image
      network   = "${var.student_name}-${svc.network}-net"
      ports     = [for p in svc.ports : "${p.external}->${p.internal}"]
    }
  }
}

# CHANGED: KVM guests instead of dockur containers
output "windows_vms" {
  description = "Windows KVM VMs"
  value = {
    for name, w in local.windows : name => "${w.os} | ${w.memory_mb} MB | ${w.vcpu} vCPU | ip ${w.ip} | mac ${w.mac}"
  }
}

# main.tf - Phase 6. APPEND this block at the END of main.tf.

# Terraform knows the IPs, ports and subnets, so it writes the inventory.
# ansible/ holds the playbooks and group_vars; inventory.ini is generated and
# gitignored.
locals {
  # Built line by line so no indentation sneaks into the INI file. The router
  # host is "gw" because a host and a group cannot share the name "router".
  # Windows hosts carry no port: their login is WinRM (group_vars/windows.yml).
  inventory_content = join("\n", concat(
    [
      "# Generated by terraform apply. Do not edit; change main.tf and re-run.",
      "[dc]",
      local.dc_key != "" ? "dc ansible_host=${local.windows[local.dc_key].ip}" : "",
      "",
      "[windows_clients]",
      local.client_key != "" ? "client ansible_host=${local.windows[local.client_key].ip}" : "",
      "",
      "[linux_targets]",
    ],
    [for k, v in var.linux_hosts : "${k} ansible_host=127.0.0.1 ansible_port=${v.login_port}"],
    [
      "",
      "[router]",
      var.router != null ? "gw ansible_host=127.0.0.1 ansible_port=${var.router.login_port}" : "",
      "",
      "[windows:children]",
      "dc",
      "windows_clients",
      "",
      "[linux:children]",
      "linux_targets",
      "router",
      "",
      "[all:vars]",
      "ad_domain=${var.student_name}.local",
      "student_name=${var.student_name}",
      "dc_ip=${local.dc_ip}",
      "ad_subnet=${local.ad_subnet}",
    ],
    [for s, sn in local.seg_subnets : "${s}_subnet=${sn}"],
    [for s, ip in local.router_ips : "router_${s}_ip=${ip}"],
  ))
}

# main.tf - same Phase 6 block after the locals above:
# the resource that writes the file.
resource "local_file" "inventory" {
  filename = "${path.module}/ansible/inventory.ini"
  content  = local.inventory_content
}
