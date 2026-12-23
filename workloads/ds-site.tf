# ###############################################################
# ds-site: the Toto design system site (apps/ds-site of toto-ui), deployed
# in the dev and prod namespaces of the GKE cluster and served on "/"
# of its own hostname, created by cluster/ds-site-hostname.tf.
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
# No GCP access is granted to this KSA: the site calls no API.
resource "kubernetes_service_account_v1" "ds-site-ksa" {
    for_each = local.environments

    metadata {
        name = "ds-site"
        namespace = kubernetes_namespace_v1.env-namespace[each.key].metadata[0].name
    }
}

# ---------------------------------------------------------------
# 2. Deployment
# ---------------------------------------------------------------
# The site needs no configuration: no ConfigMap / runtime env.
variable "ds_site_image_tag" {
    description = "Image tag (<package.json version>-<short sha>, as tagged by deploy-ds-site.yml) of ds-site to deploy, per environment (keys: dev, prod). Only used when the Deployment is created: after that CI owns the image and changing this has no effect"
    type = map(string)
}
resource "kubernetes_deployment_v1" "ds-site-deployment" {
    for_each = local.environments

    metadata {
        name = "ds-site"
        namespace = kubernetes_namespace_v1.env-namespace[each.key].metadata[0].name
        labels = {
            app = "ds-site"
        }
    }
    spec {
        replicas = 1
        selector {
            match_labels = {
                app = "ds-site"
            }
        }
        template {
            metadata {
                labels = {
                    app = "ds-site"
                }
            }
            spec {
                service_account_name = kubernetes_service_account_v1.ds-site-ksa[each.key].metadata[0].name
                container {
                    name = "ds-site"
                    # The image is pulled from the environment's own Artifact Registry (managed by toto-terra)
                    image = format("europe-west1-docker.pkg.dev/%s/ds-site/ds-site:%s", each.value, var.ds_site_image_tag[each.key])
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
resource "kubernetes_service_v1" "ds-site-service" {
    for_each = local.environments

    metadata {
        name = "ds-site"
        namespace = kubernetes_namespace_v1.env-namespace[each.key].metadata[0].name
    }
    spec {
        type = "ClusterIP"
        selector = {
            app = "ds-site"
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
#    https://<ds-site hostname>/... -> this service
# ---------------------------------------------------------------
resource "kubernetes_manifest" "ds-site-route" {
    for_each = local.environments

    manifest = {
        apiVersion = "gateway.networking.k8s.io/v1"
        kind = "HTTPRoute"
        metadata = {
            name = "ds-site"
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
            hostnames = [data.terraform_remote_state.cluster.outputs.toto_design_hostnames[each.key]]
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
                            name = kubernetes_service_v1.ds-site-service[each.key].metadata[0].name
                            port = 80
                        },
                    ]
                },
            ]
        }
    }
}

# The load balancer health-checks "/" by default: point it to the app's health endpoint
resource "kubernetes_manifest" "ds-site-healthcheck" {
    for_each = local.environments

    manifest = {
        apiVersion = "networking.gke.io/v1"
        kind = "HealthCheckPolicy"
        metadata = {
            name = "ds-site"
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
                name = kubernetes_service_v1.ds-site-service[each.key].metadata[0].name
            }
        }
    }
}
