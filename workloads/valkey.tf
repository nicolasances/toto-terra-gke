# ---------------------------------------------------------------
# Valkey: buffer and fan-out of the live agent event stream of ape-tasks
# (one Redis Stream per task). ape-tasks is the only client.
# ---------------------------------------------------------------

# ---------------------------------------------------------------
# 1. Password
#    Created in toto-terra (secret "ape-tasks-redis-password" in each environment project).
#    ape-tasks reads it from Secret Manager itself; this copy is only for Valkey's requirepass.
#    NOTE: the value ends up in this repo's Terraform state, as it already is in toto-terra's.
#    Uses the _access data source: it only needs secretmanager.versions.access (roles/secretmanager.secretAccessor,
#    granted on this secret in toto-terra). google_secret_manager_secret_version also needs versions.get.
# ---------------------------------------------------------------
data "google_secret_manager_secret_version_access" "valkey-password" {
    for_each = local.environments

    project = each.value
    secret = "ape-tasks-redis-password"
    version = "latest"
}

resource "kubernetes_secret_v1" "valkey-password" {
    for_each = local.environments

    metadata {
        name = "valkey-password"
        namespace = kubernetes_namespace_v1.env-namespace[each.key].metadata[0].name
    }
    data = {
        password = data.google_secret_manager_secret_version_access.valkey-password[each.key].secret_data
    }
}

# ---------------------------------------------------------------
# 2. StatefulSet (1 replica)
#    - allkeys-lru: when memory is full, the least recently used streams (old finished runs,
#      already archived in GCS) are evicted, so the active runs can keep writing
#    - RDB snapshots only (no AOF): the stream is a live buffer, GCS is the archive
# ---------------------------------------------------------------
variable "valkey_image_tag" {
    description = "Tag of the valkey/valkey image to deploy. Check it exists on Docker Hub before changing it"
    type = string
    default = "8.0.2"
}
resource "kubernetes_stateful_set_v1" "valkey" {
    for_each = local.environments

    metadata {
        name = "valkey"
        namespace = kubernetes_namespace_v1.env-namespace[each.key].metadata[0].name
        labels = {
            app = "valkey"
        }
    }
    spec {
        replicas = 1
        service_name = "valkey"
        selector {
            match_labels = {
                app = "valkey"
            }
        }
        template {
            metadata {
                labels = {
                    app = "valkey"
                }
            }
            spec {
                container {
                    name = "valkey"
                    image = format("valkey/valkey:%s", var.valkey_image_tag)
                    command = ["sh", "-c"]
                    args = [
                        "exec valkey-server --requirepass \"$VALKEY_PASSWORD\" --maxmemory 384mb --maxmemory-policy allkeys-lru --save '60 1' --appendonly no --dir /data",
                    ]
                    port {
                        name = "redis"
                        container_port = 6379
                    }
                    env {
                        name = "VALKEY_PASSWORD"
                        value_from {
                            secret_key_ref {
                                name = kubernetes_secret_v1.valkey-password[each.key].metadata[0].name
                                key = "password"
                            }
                        }
                    }
                    # Makes valkey-cli authenticate in the probes
                    env {
                        name = "REDISCLI_AUTH"
                        value_from {
                            secret_key_ref {
                                name = kubernetes_secret_v1.valkey-password[each.key].metadata[0].name
                                key = "password"
                            }
                        }
                    }
                    readiness_probe {
                        exec {
                            command = ["valkey-cli", "ping"]
                        }
                        initial_delay_seconds = 5
                        period_seconds = 10
                        failure_threshold = 3
                    }
                    liveness_probe {
                        exec {
                            command = ["valkey-cli", "ping"]
                        }
                        initial_delay_seconds = 15
                        period_seconds = 20
                        failure_threshold = 3
                    }
                    resources {
                        requests = {
                            cpu = "100m"
                            memory = "512Mi"
                        }
                        limits = {
                            memory = "512Mi"
                        }
                    }
                    volume_mount {
                        name = "data"
                        mount_path = "/data"
                    }
                }
            }
        }
        volume_claim_template {
            metadata {
                name = "data"
            }
            spec {
                access_modes = ["ReadWriteOnce"]
                storage_class_name = "standard-rwo"
                resources {
                    requests = {
                        storage = "1Gi"
                    }
                }
            }
        }
    }

    # Autopilot mutates the workload at admission (warden). Don't try to revert it.
    lifecycle {
        ignore_changes = [
            metadata[0].annotations["autopilot.gke.io/resource-adjustment"],
            metadata[0].annotations["autopilot.gke.io/warden-version"],
            spec[0].template[0].spec[0].container[0].resources[0].limits["ephemeral-storage"],
            spec[0].template[0].spec[0].container[0].resources[0].requests["ephemeral-storage"],
            spec[0].template[0].spec[0].container[0].security_context,
            spec[0].template[0].spec[0].security_context,
            spec[0].template[0].spec[0].toleration,
        ]
    }
}

# ---------------------------------------------------------------
# 3. Service (internal to the cluster, not exposed through the Gateway)
# ---------------------------------------------------------------
resource "kubernetes_service_v1" "valkey-service" {
    for_each = local.environments

    metadata {
        name = "valkey"
        namespace = kubernetes_namespace_v1.env-namespace[each.key].metadata[0].name
    }
    spec {
        type = "ClusterIP"
        selector = {
            app = "valkey"
        }
        port {
            name = "redis"
            port = 6379
            target_port = "redis"
        }
    }
}

# ---------------------------------------------------------------
# 4. NetworkPolicy: only ape-tasks (same namespace) can reach Valkey.
#    The agents namespaces and every other workload are denied.
# ---------------------------------------------------------------
resource "kubernetes_network_policy_v1" "valkey-ingress" {
    for_each = local.environments

    metadata {
        name = "valkey-allow-ape-tasks"
        namespace = kubernetes_namespace_v1.env-namespace[each.key].metadata[0].name
    }
    spec {
        pod_selector {
            match_labels = {
                app = "valkey"
            }
        }
        policy_types = ["Ingress"]
        ingress {
            from {
                pod_selector {
                    match_labels = {
                        app = "ape-tasks"
                    }
                }
            }
            ports {
                port = "6379"
                protocol = "TCP"
            }
        }
    }
}
