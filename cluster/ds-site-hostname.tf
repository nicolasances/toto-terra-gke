# ###############################################################
# The ds-site app is served on "/" of its own hostname, not on a path of the api
# hostname: toto.design.dev.dr.<domain> (dev) and toto.design.dr.<domain> (prod).
# This file creates the hostname: DNS record, managed certificate and its
# entry in the Gateway's certificate map. The same as the suppie and money
# blocks of cluster/edge.tf.
#
# The workloads file (workloads/ds-site.tf) reads the output at the end.
# Apply cluster/ before workloads/.
# ###############################################################

locals {
    # ds-site (workloads/ds-site.tf)
    toto_design_hostnames = {
        dev = format("toto.design.dev.%s", local.subdomain)
        prod = format("toto.design.%s", local.subdomain)
    }
}
resource "google_dns_record_set" "toto-design-hostname" {
    for_each = local.toto_design_hostnames

    managed_zone = google_dns_managed_zone.domain-zone.name
    name = format("%s.", each.value)
    type = "A"
    ttl = 300
    rrdatas = [google_compute_global_address.gateway-ip.address]
}
resource "google_certificate_manager_dns_authorization" "toto-design-hostname" {
    for_each = local.toto_design_hostnames

    name = format("%s-toto-design-hostname-dns-auth", each.key)
    domain = each.value
    depends_on = [google_project_service.certificatemanager-api]
}
resource "google_dns_record_set" "toto-design-hostname-dns-auth" {
    for_each = local.toto_design_hostnames

    managed_zone = google_dns_managed_zone.domain-zone.name
    name = google_certificate_manager_dns_authorization.toto-design-hostname[each.key].dns_resource_record[0].name
    type = google_certificate_manager_dns_authorization.toto-design-hostname[each.key].dns_resource_record[0].type
    ttl = 300
    rrdatas = [google_certificate_manager_dns_authorization.toto-design-hostname[each.key].dns_resource_record[0].data]
}
# Separate certificate on purpose: changing the domains of gateway-cert would replace it,
# and the api hostnames would lose HTTPS until the new one is ACTIVE
resource "google_certificate_manager_certificate" "toto-design-cert" {
    name = "gke-toto-design-cert"
    managed {
        domains = values(local.toto_design_hostnames)
        dns_authorizations = [for auth in google_certificate_manager_dns_authorization.toto-design-hostname : auth.id]
    }
}
# The Gateway's https listener has no hostname filter: the cert map picks this certificate by SNI
resource "google_certificate_manager_certificate_map_entry" "toto-design-hostname" {
    for_each = local.toto_design_hostnames

    name = format("%s-toto-design-hostname", each.key)
    map = google_certificate_manager_certificate_map.gateway-certmap.name
    hostname = each.value
    certificates = [google_certificate_manager_certificate.toto-design-cert.id]
}

# Read by workloads/ds-site.tf (remote state), for the HTTPRoute's hostnames
output "toto_design_hostnames" {
    value = local.toto_design_hostnames
}
