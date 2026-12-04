# Network mode "labfw": firewall mode with labfw (onek8s/azure-lab-fw, modules/labfw) in the hub instead of Azure
# Firewall. It enforces the child Firewall Policy of main.firewall.policies.tf together with the parent -
# the same policies a hub Firewall would get - and holds the build tenant's egress rules in the parent
# (main.firewall.tf). The management and client VNets here and the AKS cells of onek8s/aks-terraform (shared/,
# `hub`: peered to the hub only, 0.0.0.0/0 to labfw, its DNS proxy) send everything to it like to the Firewall.
#
# The optional WireGuard VPN connects agent and management machines outside Azure: its client pool is treated as
# management (ipg-mgmt in the policies, the API server private endpoints' NSG).
locals {
  labfw_vpn      = local.labfw && var.labfw.vpn.enabled
  labfw_vpn_pool = local.labfw_vpn ? [cidrsubnet(var.labfw.vpn.address, 0, 0)] : []
  # Routed through labfw: the hub, the spokes of this stack and every environment's cells (firewall_environments) - its DNS
  # proxy clients and what its NSG lets in
  labfw_cell_prefixes    = distinct(flatten([for s in values(local.firewall_spokes) : concat(s.system_prefixes, s.shared_prefixes, flatten([for z in values(s.zones) : z.prefixes]))]))
  labfw_trusted_prefixes = concat(local.hub_vnet.address_space, [var.management_address_space, var.client_address_space], local.labfw_cell_prefixes)
}

module "labfw" {
  source = "../../modules/labfw"
  count  = local.labfw ? 1 : 0
  providers = {
    azurerm = azurerm.connectivity
    azapi   = azapi
  }

  location            = var.location
  resource_group_name = "rg-hub-labfw-${var.location}"
  hub_virtual_network = local.hub_vnet
  subnet_prefix       = var.labfw.subnet_prefix
  policy_id           = azurerm_firewall_policy.child[0].id
  trusted_prefixes    = local.labfw_trusted_prefixes
  vm_size             = var.labfw.vm_size
  arch                = var.labfw.arch
  # Provisioning key; the VM is managed with Run Command, and with SSH over the VPN where var.labfw.ssh allows it
  admin_ssh_public_key   = tls_private_key.vm.public_key_openssh
  ssh                    = var.labfw.ssh
  release_version        = var.labfw.release_version
  release_repo           = var.labfw.release_repo
  dns_proxy              = true # also the VPN clients' DNS server for the private link zones
  reader_scopes          = ["/subscriptions/${module.platform.connectivity_subscription_id}"]
  operator_principal_ids = var.labfw.operator_principal_ids
  log_analytics          = var.labfw.log_analytics
  tags                   = var.tags

  vpn = {
    enabled         = var.labfw.vpn.enabled
    address         = var.labfw.vpn.address
    listen_port     = var.labfw.vpn.listen_port
    source_prefixes = var.labfw.vpn.source_prefixes
    client_routes   = local.labfw_trusted_prefixes
    peers           = var.labfw.vpn.peers
  }

  # The policy hierarchy is complete before labfw first reads it
  depends_on = [
    azurerm_firewall_policy_rule_collection_group.build_tenant,
    azurerm_firewall_policy_rule_collection_group.environment,
  ]
}

# VPN clients reach the API server private endpoints like the runners and the jump host. labfw SNATs their
# traffic to private destinations (private endpoints answer the source directly), so the NSG sees labfw's address;
# what may pass is decided by the policy (rcg-build-tenant, management-vpn).
resource "azurerm_network_security_rule" "management_api_pe_vpn" {
  count                       = local.labfw_vpn ? 1 : 0
  name                        = "allow-labfw-vpn-to-api-servers"
  priority                    = 110
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "443"
  source_address_prefix       = module.labfw[0].private_ip
  destination_address_prefix  = local.management.snet_aks_api_pe
  resource_group_name         = azurerm_resource_group.management_network.name
  network_security_group_name = azurerm_network_security_group.management["aks-api-pe"].name
}

resource "azurerm_network_security_rule" "management_jump_vpn" {
  count                       = local.labfw_vpn ? 1 : 0
  name                        = "allow-labfw-vpn-ssh"
  priority                    = 110
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "22"
  source_address_prefix       = module.labfw[0].private_ip
  destination_address_prefix  = local.management.snet_jump
  resource_group_name         = azurerm_resource_group.management_network.name
  network_security_group_name = azurerm_network_security_group.management["jump"].name
}

# Hybrid labfw (onek8s/azure-lab-fw, platform: generic): the policy stays here, the firewall runs elsewhere and only
# reads it - the policies and their IP groups (one resource group) and the service tag list, nothing else
resource "azurerm_role_definition" "labfw_service_tags" {
  provider    = azurerm.connectivity
  count       = length(var.labfw_hybrid_reader_principal_ids) > 0 ? 1 : 0
  name        = "OneK8s labfw Service Tag Reader"
  scope       = "/subscriptions/${module.platform.connectivity_subscription_id}"
  description = "Reads the Azure service tag list (labfw resolves service tags in Firewall Policy rules)."

  permissions {
    actions = ["Microsoft.Network/locations/serviceTags/read"]
  }

  assignable_scopes = ["/subscriptions/${module.platform.connectivity_subscription_id}"]
}

resource "azurerm_role_assignment" "labfw_hybrid_policy_reader" {
  provider             = azurerm.connectivity
  for_each             = local.firewall_policies ? toset(var.labfw_hybrid_reader_principal_ids) : toset([])
  scope                = azurerm_resource_group.firewall_policies[0].id
  role_definition_name = "Reader"
  principal_id         = each.value
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "labfw_hybrid_service_tags" {
  provider           = azurerm.connectivity
  for_each           = toset(var.labfw_hybrid_reader_principal_ids)
  scope              = "/subscriptions/${module.platform.connectivity_subscription_id}"
  role_definition_id = azurerm_role_definition.labfw_service_tags[0].role_definition_resource_id
  principal_id       = each.value
  principal_type     = "ServicePrincipal"
}

# The lab's power switch (onek8s/aks-terraform, workflow "Lab power"): the environments' apply identities stop
# labfw after the cells and start it before them - start, deallocate and read the VM, nothing else on it (no Run
# Command, no change to it). A custom role at labfw's resource group, like the service tag reader above.
resource "azurerm_role_definition" "labfw_power" {
  provider    = azurerm.connectivity
  count       = local.labfw ? 1 : 0
  name        = "OneK8s labfw Power (${var.location})"
  scope       = module.labfw[0].resource_group_id
  description = "Starts and deallocates labfw's virtual machine (the lab's power switch); reads it and its instance view."

  permissions {
    actions = [
      "Microsoft.Compute/virtualMachines/read",
      "Microsoft.Compute/virtualMachines/instanceView/read",
      "Microsoft.Compute/virtualMachines/start/action",
      "Microsoft.Compute/virtualMachines/deallocate/action",
    ]
  }

  assignable_scopes = [module.labfw[0].resource_group_id]
}

resource "azurerm_role_assignment" "labfw_power" {
  provider           = azurerm.connectivity
  for_each           = local.labfw ? var.environments : {}
  scope              = module.labfw[0].resource_group_id
  role_definition_id = azurerm_role_definition.labfw_power[0].role_definition_resource_id
  principal_id       = azurerm_user_assigned_identity.aks["${each.key}-apply"].principal_id
  principal_type     = "ServicePrincipal"
}
