# terraform.tfvars: student (carter)

student_name = "carter"

# Docker segments. Each becomes carter-NAME-net
networks = ["devops", "internal", "web"]

# NEW: the Windows VMs share one libvirt NAT network. This server has no
# "default" network, so main.tf creates carter-ad on this subnet.
windows_network = "carter-ad"
windows_subnet  = "192.168.122.0/24"

# NEW: explicit subnets so the router playbook can write static routes.
network_subnets = {
  devops   = "10.10.4.0/24"
  internal = "10.10.5.0/24"
  web      = "10.10.6.0/24"
}

services = {
  gitea = {
    image   = "gitea/gitea:latest"
    network = "devops"
    ports   = [{ internal = 3000, external = 9000 }]
  }
  apache = {
    image   = "httpd"
    network = "web"
    ports   = [{ internal = 80, external = 9001 }]
  }
}

# CHANGED: KVM virtual machines from the golden images. The DC profile is
# win2025core; ip is static because the client's DNS must point at the DC.
vms = {
  "carter-win2025core" = {
    os          = "win2025core"
    ip          = "192.168.122.20"
    rdp_port    = 9004
    viewer_port = 9005
  }
  "carter-win11" = {
    os          = "win11"
    ip          = "192.168.122.21"
    rdp_port    = 9002
    viewer_port = 9003
  }
}
