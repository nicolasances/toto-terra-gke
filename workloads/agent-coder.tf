# ---------------------------------------------------------------
# agent-coder: takes one GitHub issue, opens one PR, exits.
# Runs as a KEDA ScaledJob driven by a Pub/Sub backlog: each pod pulls ONE message,
# runs the task and exits. Needs KEDA, installed by platform/ (apply that first).
#
# Separate namespaces from the services (agents-dev / agents-prod), mapped to the same
# toto projects as dev / prod (which hold the secrets, the agents-data bucket and the image).
# The task queue (topic agentcodertasks, subscription agentcodertasks-sub) lives in the toto
# project, with its IAM, and is managed in toto-terra. Message contract: {"taskId": "<id>"};
# task.json stays in gs://<toto project>-agents-data/coder/<taskId>/task.json
# ---------------------------------------------------------------
locals {
    agent_environments = {
        for env, project in local.environments : env => {
            namespace = format("agents-%s", env)
            toto_project = project
        }
    }
}

variable "agent_coder_image_tag" {
    description = "Image tag of agent-coder to deploy, per environment (keys: dev, prod). Only used when the ScaledJob is created: after that CI owns the image and changing this has no effect"
    type = map(string)
}
variable "agent_coder_max_replicas" {
    description = "Maximum number of agent-coder jobs running at once, per environment (keys: dev, prod)"
    type = map(number)
    default = {
        dev = 10
        prod = 10
    }
}
variable "agent_coder_cpu" {
    description = "CPU of an agent-coder pod (request = limit)"
    type = string
    default = "1"
}
variable "agent_coder_memory" {
    description = "Memory of an agent-coder pod (request = limit)"
    type = string
    default = "2Gi"
}
variable "agent_coder_ephemeral_storage" {
    description = "Ephemeral storage of an agent-coder pod (request = limit): holds the cloned repo"
    type = string
    default = "5Gi"
}

# ---------------------------------------------------------------
# 1. Namespaces and Kubernetes Service Account
# ---------------------------------------------------------------
# Workload Identity (direct federation, no Google service account): the grants in the toto
# projects (secrets, bucket) are made in toto-terra for the principal
# ns/agents-<env>/sa/agent-coder.
resource "kubernetes_namespace_v1" "agents-namespace" {
    for_each = local.agent_environments

    metadata {
        name = each.value.namespace
    }
}

resource "kubernetes_service_account_v1" "agent-coder-ksa" {
    for_each = local.agent_environments

    metadata {
        name = "agent-coder"
        namespace = kubernetes_namespace_v1.agents-namespace[each.key].metadata[0].name
    }
}

# ---------------------------------------------------------------
# 2. KEDA: authentication and ScaledJob
# ---------------------------------------------------------------
# GCP pod identity: KEDA's operator reads the backlog from Cloud Monitoring with its own
# Workload Identity (roles/monitoring.viewer on each toto project, granted in toto-terra)
resource "kubernetes_manifest" "agent-coder-trigger-auth" {
    for_each = local.agent_environments

    manifest = {
        apiVersion = "keda.sh/v1alpha1"
        kind = "TriggerAuthentication"
        metadata = {
            name = "agent-coder-gcp"
            namespace = kubernetes_namespace_v1.agents-namespace[each.key].metadata[0].name
        }
        spec = {
            podIdentity = {
                provider = "gcp"
            }
        }
    }
}

# CI (GitHub Actions in agent-coder) owns the image after creation: it patches the ScaledJob
# (field manager "kubectl-patch"). lifecycle.ignore_changes can't protect it on a kubernetes_manifest:
# the provider still sends the whole manifest, so Terraform would revert the image (or conflict).
# Instead, read the image that is live and send it back unchanged. When the ScaledJob doesn't
# exist yet (first apply, new environment), the list is empty and var.agent_coder_image_tag is used.
data "kubernetes_resources" "agent-coder-scaledjob-live" {
    for_each = local.agent_environments

    api_version = "keda.sh/v1alpha1"
    kind = "ScaledJob"
    # The namespace name (not the resource) so it is read at plan time
    namespace = each.value.namespace
    field_selector = "metadata.name=agent-coder"
}

locals {
    agent_coder_image = {
        for env, e in local.agent_environments : env => try(
            data.kubernetes_resources.agent-coder-scaledjob-live[env].objects[0].spec.jobTargetRef.template.spec.containers[0].image,
            format("europe-west1-docker.pkg.dev/%s/agent-coder/agent-coder:%s", e.toto_project, var.agent_coder_image_tag[env]),
        )
    }
}

resource "kubernetes_manifest" "agent-coder-scaledjob" {
    for_each = local.agent_environments

    manifest = {
        apiVersion = "keda.sh/v1alpha1"
        kind = "ScaledJob"
        metadata = {
            name = "agent-coder"
            namespace = kubernetes_namespace_v1.agents-namespace[each.key].metadata[0].name
        }
        spec = {
            pollingInterval = 30
            maxReplicaCount = var.agent_coder_max_replicas[each.key]
            successfulJobsHistoryLimit = 3
            failedJobsHistoryLimit = 3
            # "default" subtracts the running jobs from the backlog. The Pub/Sub backlog counts
            # leased-but-unacked messages too, so jobs already working on a message don't spawn duplicates.
            scalingStrategy = {
                strategy = "default"
            }
            triggers = [
                {
                    type = "gcp-pubsub"
                    authenticationRef = {
                        name = "agent-coder-gcp"
                    }
                    metadata = {
                        # KEDA's gcp-pubsub scaler has no projectID field: the project must be in the
                        # subscription name, otherwise it defaults to the GKE project.
                        subscriptionName = "projects/${each.value.toto_project}/subscriptions/agentcodertasks-sub"
                        mode = "SubscriptionSize"
                        # One job per message
                        value = "1"
                    }
                },
            ]
            jobTargetRef = {
                # Retries come from Pub/Sub redelivery (with backoff), not from Kubernetes
                backoffLimit = 0
                # Hard backstop (3h15m), above the runner's own 3h timeout
                activeDeadlineSeconds = 11700
                template = {
                    metadata = {
                        annotations = {
                            "cluster-autoscaler.kubernetes.io/safe-to-evict" = "false"
                        }
                    }
                    spec = {
                        serviceAccountName = kubernetes_service_account_v1.agent-coder-ksa[each.key].metadata[0].name
                        restartPolicy = "Never"
                        # Time for the runner to nack its message on SIGTERM
                        terminationGracePeriodSeconds = 60
                        containers = [
                            {
                                name = "agent-coder"
                                # The live image (owned by CI), or the initial tag on creation: see the data source above
                                image = local.agent_coder_image[each.key]
                                env = [
                                    { name = "GCP_PID", value = each.value.toto_project },
                                    # The runner reads the subscription's project from GCP_PID
                                    { name = "PUBSUB_SUBSCRIPTION", value = "agentcodertasks-sub" },
                                    { name = "TASK_TIMEOUT_SECONDS", value = "10800" },
                                    # ape-tasks, through the same public hostname as its HTTPRoute (see ape-tasks.tf §5)
                                    { name = "APE_TASKS_API_URL", value = format("https://%s/apetasks", data.terraform_remote_state.cluster.outputs.env_hostnames[each.key]) },
                                ]
                                resources = {
                                    requests = {
                                        cpu = var.agent_coder_cpu
                                        memory = var.agent_coder_memory
                                        "ephemeral-storage" = var.agent_coder_ephemeral_storage
                                    }
                                    limits = {
                                        cpu = var.agent_coder_cpu
                                        memory = var.agent_coder_memory
                                        "ephemeral-storage" = var.agent_coder_ephemeral_storage
                                    }
                                }
                            },
                        ]
                    }
                }
            }
        }
    }

    # Other managers own fields Terraform also sets: "kubectl-patch" (CI) the image, and "keda" the
    # CPU request/limit (rewritten when KEDA adds its finalizer). Terraform sends the same values
    # (the image is read back from the cluster), so taking ownership back changes nothing live.
    field_manager {
        force_conflicts = true
    }

    depends_on = [kubernetes_manifest.agent-coder-trigger-auth]
}

# ---------------------------------------------------------------
# 3. CI deployer: lets toto-cicd@<env project> roll out a new image
#    (patch of the ScaledJob) in its own agents namespace only
# ---------------------------------------------------------------
resource "kubernetes_role_v1" "agents-ci-deployer" {
    for_each = local.agent_environments

    metadata {
        name = "ci-deployer"
        namespace = kubernetes_namespace_v1.agents-namespace[each.key].metadata[0].name
    }

    rule {
        api_groups = ["keda.sh"]
        resources = ["scaledjobs"]
        verbs = ["get", "patch"]
    }

    # Read-only, for debugging from CI
    rule {
        api_groups = ["batch"]
        resources = ["jobs"]
        verbs = ["get", "list", "watch"]
    }
    rule {
        api_groups = [""]
        resources = ["pods"]
        verbs = ["get", "list", "watch"]
    }
}

resource "kubernetes_role_binding_v1" "agents-ci-deployer" {
    for_each = local.agent_environments

    metadata {
        name = "ci-deployer"
        namespace = kubernetes_namespace_v1.agents-namespace[each.key].metadata[0].name
    }
    role_ref {
        api_group = "rbac.authorization.k8s.io"
        kind = "Role"
        name = kubernetes_role_v1.agents-ci-deployer[each.key].metadata[0].name
    }
    subject {
        api_group = "rbac.authorization.k8s.io"
        kind = "User"
        name = format("toto-cicd@%s.iam.gserviceaccount.com", each.value.toto_project)
    }
}
