# ###############################################################
# ape-ui: a Next.js web app made from the toto-ui app template, deployed
# in the dev and prod namespaces of the GKE cluster and served on "/"
# of its own hostname, created by cluster/ape-ui-hostname.tf.
#
# Terraform owns the shape of the workload. The image is set by Terraform only
# when the Deployment is created: after that, the app's CI/CD pipeline deploys
# new images (kubectl set image). The pipeline's access to the namespace is
# given by workloads/ci-deployer.tf.
# Apply cluster/ first.
# ###############################################################

# ---------------------------------------------------------------
# 1. Kubernetes Service Account (one per environment namespace)
# ---------------------------------------------------------------
# No GCP access is granted to this KSA: the app calls Google APIs only through its backends.
resource "kubernetes_service_account_v1" "ape-ui-ksa" {
    for_each = local.environments

    metadata {
        name = "ape-ui"
        namespace = kubernetes_namespace_v1.env-namespace[each.key].metadata[0].name
    }
}

# ---------------------------------------------------------------
# 2. Deployment
# ---------------------------------------------------------------
# The NEXT_PUBLIC_* variables (API endpoints, Google client ID) are baked into the image at
# build time (the app's deploy.yml): no ConfigMap / runtime env is needed.
variable "ape_ui_image_tag" {
    description = "Image tag (<package.json version>-<short sha>, as tagged by deploy.yml) of ape-ui to deploy, per environment (keys: dev, prod). Only used when the Deployment is created: after that CI owns the image and changing this has no effect"
    type = map(string)
}
resource "kubernetes_deployment_v1" "ape-ui-deployment" {
    for_each = local.environments

    metadata {
        name = "ape-ui"
        namespace = kubernetes_namespace_v1.env-namespace[each.key].metadata[0].name
        labels = {
            app = "ape-ui"
        }
    }
    spec {
        replicas = 1
        selector {
            match_labels = {
                app = "ape-ui"
            }
        }
        template {
            metadata {
                labels = {
                    app = "ape-ui"
                }
            }
            spec {
                service_account_name = kubernetes_service_account_v1.ape-ui-ksa[each.key].metadata[0].name
                container {
                    name = "ape-ui"
                    # The image is pulled from the environment's own Artifact Registry (managed by toto-terra)
                    image = format("europe-west1-docker.pkg.dev/%s/ape-ui/ape-ui:%s", each.value, var.ape_ui_image_tag[each.key])
                    # The Next.js standalone server runs with PORT=8080
                    port {
                        name = "http"
                        container_port = 8080
                    }
                    readiness_probe {
                        http_get {
                            path = "/api/health"
                            port = "http"
                        }
                        initial_delay_seconds = 5
                        period_seconds = 10
                        failure_threshold = 3
                    }
                    liveness_probe {
                        http_get {
                            path = "/api/health"
                            port = "http"
                        }
                        initial_delay_seconds = 20
                        period_seconds = 20
                        failure_threshold = 3
                    }
                    # Next.js needs more memory than a totoms service. Starting point: tune after watching real usage
                    resources {
                        requests = {
                            cpu = "250m"
                            memory = "512Mi"
                        }
                        limits = {
                            cpu = "1"
                            memory = "1Gi"
                        }
                    }
                }
            }
        }
    }

    # Autopilot mutates the Deployment at admission (warden): it adds annotations, default
    # ephemeral-storage, security contexts and an arch toleration. Don't try to revert them.
    lifecycle {
        ignore_changes = [
            metadata[0].annotations["autopilot.gke.io/resource-adjustment"],
            metadata[0].annotations["autopilot.gke.io/warden-version"],
            spec[0].template[0].spec[0].container[0].resources[0].limits["ephemeral-storage"],
            spec[0].template[0].spec[0].container[0].resources[0].requests["ephemeral-storage"],
            spec[0].template[0].spec[0].container[0].security_context,
            spec[0].template[0].spec[0].security_context,
            spec[0].template[0].spec[0].toleration,
            # CI (GitHub Actions in the app's repo) owns the image after creation:
            # it runs `kubectl set image`. Terraform only sets it when it creates the Deployment.
            spec[0].template[0].spec[0].container[0].image,
        ]
    }
}

# ---------------------------------------------------------------
# 3. Service (internal to the cluster)
# ---------------------------------------------------------------
resource "kubernetes_service_v1" "ape-ui-service" {
    for_each = local.environments

    metadata {
        name = "ape-ui"
        namespace = kubernetes_namespace_v1.env-namespace[each.key].metadata[0].name
    }
    spec {
        type = "ClusterIP"
        selector = {
            app = "ape-ui"
        }
        port {
            name = "http"
            port = 80
            target_port = "http"
        }
    }

    # The GKE NEG controller (used by the Gateway) annotates the Service. Don't try to revert it.
    lifecycle {
        ignore_changes = [
            metadata[0].annotations["cloud.google.com/neg"],
            metadata[0].annotations["cloud.google.com/neg-status"],
        ]
    }
}

# ---------------------------------------------------------------
# 4. Public exposure through the shared Gateway
#    https://<ape hostname>/... -> this service
# ---------------------------------------------------------------
resource "kubernetes_manifest" "ape-ui-route" {
    for_each = local.environments

    manifest = {
        apiVersion = "gateway.networking.k8s.io/v1"
        kind = "HTTPRoute"
        metadata = {
            name = "ape-ui"
            namespace = kubernetes_namespace_v1.env-namespace[each.key].metadata[0].name
        }
        spec = {
            parentRefs = [
                {
                    name = local.gateway_name
                    namespace = kubernetes_namespace_v1.gateway-namespace.metadata[0].name
                    sectionName = "https"
                },
            ]
            # Own hostname (created by the cluster/ file), the whole app is served on "/"
            hostnames = [data.terraform_remote_state.cluster.outputs.ape_hostnames[each.key]]
            rules = [
                {
                    matches = [
                        {
                            path = {
                                type = "PathPrefix"
                                value = "/"
                            }
                        },
                    ]
                    backendRefs = [
                        {
                            name = kubernetes_service_v1.ape-ui-service[each.key].metadata[0].name
                            port = 80
                        },
                    ]
                },
            ]
        }
    }
}

# The load balancer health-checks "/" by default: point it to the app's health endpoint
resource "kubernetes_manifest" "ape-ui-healthcheck" {
    for_each = local.environments

    manifest = {
        apiVersion = "networking.gke.io/v1"
        kind = "HealthCheckPolicy"
        metadata = {
            name = "ape-ui"
            namespace = kubernetes_namespace_v1.env-namespace[each.key].metadata[0].name
        }
        spec = {
            default = {
                config = {
                    type = "HTTP"
                    httpHealthCheck = {
                        requestPath = "/api/health"
                    }
                }
            }
            targetRef = {
                group = ""
                kind = "Service"
                name = kubernetes_service_v1.ape-ui-service[each.key].metadata[0].name
            }
        }
    }
}
