# ###############################################################
# The ape-ui app is served on "/" of its own hostname, not on a path of the api
# hostname: ape.dev.dr.<domain> (dev) and ape.dr.<domain> (prod).
# This file creates the hostname: DNS record, managed certificate and its
# entry in the Gateway's certificate map. The same as the suppie and money
# blocks of cluster/edge.tf.
#
# The workloads file (workloads/ape-ui.tf) reads the output at the end.
# Apply cluster/ before workloads/.
# ###############################################################

locals {
    # ape-ui (workloads/ape-ui.tf)
    ape_hostnames = {
        dev = format("ape.dev.%s", local.subdomain)
        prod = format("ape.%s", local.subdomain)
    }
}
resource "google_dns_record_set" "ape-hostname" {
    for_each = local.ape_hostnames

    managed_zone = google_dns_managed_zone.domain-zone.name
    name = format("%s.", each.value)
    type = "A"
    ttl = 300
    rrdatas = [google_compute_global_address.gateway-ip.address]
}
resource "google_certificate_manager_dns_authorization" "ape-hostname" {
    for_each = local.ape_hostnames

    name = format("%s-ape-hostname-dns-auth", each.key)
    domain = each.value
    depends_on = [google_project_service.certificatemanager-api]
}
resource "google_dns_record_set" "ape-hostname-dns-auth" {
    for_each = local.ape_hostnames

    managed_zone = google_dns_managed_zone.domain-zone.name
    name = google_certificate_manager_dns_authorization.ape-hostname[each.key].dns_resource_record[0].name
    type = google_certificate_manager_dns_authorization.ape-hostname[each.key].dns_resource_record[0].type
    ttl = 300
    rrdatas = [google_certificate_manager_dns_authorization.ape-hostname[each.key].dns_resource_record[0].data]
}
# Separate certificate on purpose: changing the domains of gateway-cert would replace it,
# and the api hostnames would lose HTTPS until the new one is ACTIVE
resource "google_certificate_manager_certificate" "ape-cert" {
    name = "gke-ape-cert"
    managed {
        domains = values(local.ape_hostnames)
        dns_authorizations = [for auth in google_certificate_manager_dns_authorization.ape-hostname : auth.id]
    }
}
# The Gateway's https listener has no hostname filter: the cert map picks this certificate by SNI
resource "google_certificate_manager_certificate_map_entry" "ape-hostname" {
    for_each = local.ape_hostnames

    name = format("%s-ape-hostname", each.key)
    map = google_certificate_manager_certificate_map.gateway-certmap.name
    hostname = each.value
    certificates = [google_certificate_manager_certificate.ape-cert.id]
}

# Read by workloads/ape-ui.tf (remote state), for the HTTPRoute's hostnames
output "ape_hostnames" {
    value = local.ape_hostnames
}
