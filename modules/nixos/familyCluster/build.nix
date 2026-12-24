# Builds: a registry for the platform, one BuildKit per tenant, and famd's
# RBAC. Returns services.k3s.manifests entries.
#
# Who can reach what:
#
#   famd (host) --build--> buildkitd.b-<tenant> --pulls--> the internet
#   famd (host) --push---> registry.fam-system
#   containerd (host) --pull--> registry.fam-system   (registries.yaml mirror)
#
# Builders run tenants' Dockerfile RUN steps, so they get what tenant apps
# get -- gVisor, a quota, egress to the internet only -- plus no way to reach
# the registry: famd takes each image from the builder and pushes it itself,
# so no tenant can write into another tenant's repository. The registry
# accepts connections from the host only.
{
  cfg,
  lib,
  buildkitImage,
  registryImage,
  ...
}: let
  image = img: "${img.imageName}:${img.imageTag}";
  registryLabels."app.kubernetes.io/name" = "registry";
  builderLabels."app.kubernetes.io/name" = "buildkitd";

  egressInternet = [
    {
      to = [
        {
          namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "kube-system";
          podSelector.matchLabels."k8s-app" = "kube-dns";
        }
      ];
      ports = [
        {
          protocol = "UDP";
          port = 53;
        }
        {
          protocol = "TCP";
          port = 53;
        }
      ];
    }
    {
      to = [
        {
          ipBlock = {
            cidr = "0.0.0.0/0";
            except = cfg.blockedNetworks;
          };
        }
      ];
    }
  ];

  registry = [
    {
      apiVersion = "v1";
      kind = "ConfigMap";
      metadata = {
        name = "registry";
        namespace = "fam-system";
      };
      data."config.yml" = builtins.toJSON {
        version = 0.1;
        log.level = "warn";
        storage = {
          filesystem.rootdirectory = "/var/lib/registry";
          delete.enabled = true;
        };
        http.addr = ":5000";
      };
    }
    {
      apiVersion = "v1";
      kind = "PersistentVolumeClaim";
      metadata = {
        name = "registry";
        namespace = "fam-system";
      };
      spec = {
        accessModes = ["ReadWriteOnce"];
        storageClassName = cfg.storageClass;
        resources.requests.storage = cfg.registrySize;
      };
    }
    {
      apiVersion = "apps/v1";
      kind = "Deployment";
      metadata = {
        name = "registry";
        namespace = "fam-system";
      };
      spec = {
        replicas = 1;
        strategy.type = "Recreate";
        selector.matchLabels = registryLabels;
        template = {
          metadata.labels = registryLabels;
          spec = {
            automountServiceAccountToken = false;
            containers = [
              {
                name = "registry";
                image = image registryImage;
                imagePullPolicy = "Never";
                args = ["serve" "/etc/registry/config.yml"];
                ports = [
                  {
                    name = "registry";
                    containerPort = 5000;
                  }
                ];
                readinessProbe = {
                  httpGet = {
                    path = "/v2/";
                    port = 5000;
                  };
                  periodSeconds = 2;
                };
                volumeMounts = [
                  {
                    name = "data";
                    mountPath = "/var/lib/registry";
                  }
                  {
                    name = "config";
                    mountPath = "/etc/registry";
                  }
                ];
                securityContext = {
                  allowPrivilegeEscalation = false;
                  capabilities.drop = ["ALL"];
                };
                resources = {
                  requests = {
                    cpu = "50m";
                    memory = "64Mi";
                  };
                  limits.memory = "512Mi";
                };
              }
            ];
            volumes = [
              {
                name = "data";
                persistentVolumeClaim.claimName = "registry";
              }
              {
                name = "config";
                configMap.name = "registry";
              }
            ];
          };
        };
      };
    }
    {
      apiVersion = "v1";
      kind = "Service";
      metadata = {
        name = "registry";
        namespace = "fam-system";
      };
      spec = {
        type = "ClusterIP";
        clusterIP = cfg.registryClusterIP;
        selector = registryLabels;
        ports = [
          {
            name = "registry";
            port = 5000;
            targetPort = "registry";
          }
        ];
      };
    }
    {
      # No pod may talk to the registry, and it talks to nobody. The host
      # (famd pushing, containerd pulling) is always allowed by kube-router.
      apiVersion = "networking.k8s.io/v1";
      kind = "NetworkPolicy";
      metadata = {
        name = "registry";
        namespace = "fam-system";
      };
      spec = {
        podSelector.matchLabels = registryLabels;
        policyTypes = ["Ingress" "Egress"];
      };
    }
  ];

  builderNamespaces = {
    matchExpressions = [
      {
        key = "fam.nel.family/builder";
        operator = "Exists";
      }
    ];
  };

  builderPolicy = [
    {
      # Builder pods are privileged *inside* gVisor (BuildKit runs its own
      # containers), which is only safe because the sandbox is still there.
      apiVersion = "admissionregistration.k8s.io/v1";
      kind = "ValidatingAdmissionPolicy";
      metadata.name = "fam-builder-pods";
      spec = {
        failurePolicy = "Fail";
        matchConstraints = {
          namespaceSelector = builderNamespaces;
          resourceRules = [
            {
              apiGroups = [""];
              apiVersions = ["v1"];
              resources = ["pods"];
              operations = ["CREATE" "UPDATE"];
            }
          ];
        };
        validations = [
          {
            expression = "object.spec.?runtimeClassName.orValue('') == 'gvisor'";
            message = "builder pods must run under gVisor";
          }
          {
            expression = "!object.spec.?hostNetwork.orValue(false) && !object.spec.?hostPID.orValue(false) && !object.spec.?hostIPC.orValue(false) && object.spec.?volumes.orValue([]).all(v, !has(v.hostPath))";
            message = "builder pods may not use host namespaces or hostPath";
          }
        ];
      };
    }
    {
      apiVersion = "admissionregistration.k8s.io/v1";
      kind = "ValidatingAdmissionPolicyBinding";
      metadata.name = "fam-builder-pods";
      spec = {
        policyName = "fam-builder-pods";
        validationActions = ["Deny"];
      };
    }
  ];

  mkBuilder = name: _: let
    ns = "b-${name}";
  in [
    {
      apiVersion = "v1";
      kind = "Namespace";
      metadata = {
        name = ns;
        labels = {
          "fam.nel.family/builder" = name;
          "pod-security.kubernetes.io/enforce" = "privileged";
        };
      };
    }
    {
      apiVersion = "v1";
      kind = "ResourceQuota";
      metadata = {
        name = "builder";
        namespace = ns;
      };
      # No limits.cpu/memory here: nobody but this module creates pods in a
      # builder namespace, so the container limits below are the real cap,
      # and a quota equal to them is always exceeded by gVisor's pod
      # overhead (RuntimeClass, added to the pod's limits).
      spec.hard = {
        "requests.storage" = cfg.builder.cacheSize;
        pods = "2";
        "services.nodeports" = "0";
        "services.loadbalancers" = "0";
      };
    }
    {
      apiVersion = "networking.k8s.io/v1";
      kind = "NetworkPolicy";
      metadata = {
        name = "builder";
        namespace = ns;
      };
      spec = {
        podSelector = {};
        policyTypes = ["Ingress" "Egress"];
        egress = egressInternet;
      };
    }
    {
      apiVersion = "v1";
      kind = "ConfigMap";
      metadata = {
        name = "buildkitd";
        namespace = ns;
      };
      data."buildkitd.toml" = ''
        [worker.oci]
          enabled = true
          gc = true
          gckeepstorage = "${cfg.builder.keepStorage}"
        [worker.containerd]
          enabled = false
        ${cfg.builder.extraConfig}
      '';
    }
    {
      apiVersion = "v1";
      kind = "PersistentVolumeClaim";
      metadata = {
        name = "cache";
        namespace = ns;
      };
      spec = {
        accessModes = ["ReadWriteOnce"];
        storageClassName = cfg.storageClass;
        resources.requests.storage = cfg.builder.cacheSize;
      };
    }
    {
      apiVersion = "apps/v1";
      kind = "Deployment";
      metadata = {
        name = "buildkitd";
        namespace = ns;
      };
      spec = {
        replicas = 1;
        strategy.type = "Recreate";
        selector.matchLabels = builderLabels;
        template = {
          metadata.labels = builderLabels;
          spec = {
            runtimeClassName = "gvisor";
            automountServiceAccountToken = false;
            enableServiceLinks = false;
            containers = [
              {
                name = "buildkitd";
                image = image buildkitImage;
                imagePullPolicy = "Never";
                args = [
                  "--addr=tcp://0.0.0.0:1234"
                  "--root=/var/lib/buildkit"
                  "--config=/etc/buildkit/buildkitd.toml"
                ];
                ports = [
                  {
                    name = "buildkit";
                    containerPort = 1234;
                  }
                ];
                readinessProbe = {
                  tcpSocket.port = 1234;
                  periodSeconds = 2;
                };
                securityContext.privileged = true;
                volumeMounts = [
                  {
                    name = "cache";
                    mountPath = "/var/lib/buildkit";
                  }
                  {
                    name = "config";
                    mountPath = "/etc/buildkit";
                  }
                ];
                resources = {
                  requests = {
                    cpu = "100m";
                    memory = "256Mi";
                  };
                  limits = {
                    inherit (cfg.builder) cpu memory;
                  };
                };
              }
            ];
            volumes = [
              {
                name = "cache";
                persistentVolumeClaim.claimName = "cache";
              }
              {
                name = "config";
                configMap.name = "buildkitd";
              }
            ];
          };
        };
      };
    }
    {
      apiVersion = "v1";
      kind = "Service";
      metadata = {
        name = "buildkitd";
        namespace = ns;
      };
      spec = {
        type = "ClusterIP";
        selector = builderLabels;
        ports = [
          {
            name = "buildkit";
            port = 1234;
            targetPort = "buildkit";
          }
        ];
      };
    }
  ];

  # --- famd's identity ------------------------------------------------------

  famd =
    [
      {
        apiVersion = "v1";
        kind = "ServiceAccount";
        metadata = {
          name = "famd";
          namespace = "fam-system";
        };
      }
      {
        apiVersion = "v1";
        kind = "Secret";
        type = "kubernetes.io/service-account-token";
        metadata = {
          name = "famd-token";
          namespace = "fam-system";
          annotations."kubernetes.io/service-account.name" = "famd";
        };
      }
      {
        # famd writes FamilyApps only as fam-ci in a tenant's deploy group,
        # and reads apps' data only as fam-data in its data group, so the
        # namespace RoleBindings decide where each tenant can deploy and read.
        apiVersion = "rbac.authorization.k8s.io/v1";
        kind = "ClusterRole";
        metadata.name = "fam-famd-impersonate";
        rules = [
          {
            apiGroups = [""];
            resources = ["users"];
            verbs = ["impersonate"];
            resourceNames = ["fam-ci" "fam-data"];
          }
          {
            apiGroups = [""];
            resources = ["groups"];
            verbs = ["impersonate"];
            resourceNames = lib.concatMap (n: ["tenant-${n}-deploy" "tenant-${n}-data"]) (lib.attrNames cfg.tenants);
          }
        ];
      }
      {
        apiVersion = "rbac.authorization.k8s.io/v1";
        kind = "ClusterRoleBinding";
        metadata.name = "fam-famd-impersonate";
        roleRef = {
          apiGroup = "rbac.authorization.k8s.io";
          kind = "ClusterRole";
          name = "fam-famd-impersonate";
        };
        subjects = [
          {
            kind = "ServiceAccount";
            name = "famd";
            namespace = "fam-system";
          }
        ];
      }
      {
        # The sign-in gateway reads every app's auth policy.
        apiVersion = "rbac.authorization.k8s.io/v1";
        kind = "ClusterRole";
        metadata.name = "fam-famd-apps";
        rules = [
          {
            apiGroups = ["fam.nel.family"];
            resources = ["familyapps"];
            verbs = ["get" "list" "watch"];
          }
        ];
      }
      {
        apiVersion = "rbac.authorization.k8s.io/v1";
        kind = "ClusterRoleBinding";
        metadata.name = "fam-famd-apps";
        roleRef = {
          apiGroup = "rbac.authorization.k8s.io";
          kind = "ClusterRole";
          name = "fam-famd-apps";
        };
        subjects = [
          {
            kind = "ServiceAccount";
            name = "famd";
            namespace = "fam-system";
          }
        ];
      }
      {
        # In tenant and builder namespaces only: find the builder, read a
        # failing pod's log for the CI output.
        apiVersion = "rbac.authorization.k8s.io/v1";
        kind = "ClusterRole";
        metadata.name = "fam-famd-read";
        rules = [
          {
            apiGroups = [""];
            resources = ["pods" "services"];
            verbs = ["get" "list"];
          }
          {
            apiGroups = [""];
            resources = ["pods/log"];
            verbs = ["get"];
          }
          {
            apiGroups = [""];
            resources = ["events"];
            verbs = ["list"];
          }
          # restart_app: a template annotation, as `kubectl rollout restart`.
          # (patch can change anything in the Deployment, but the controller
          # re-applies its own fields, and admission still checks the pods.)
          {
            apiGroups = ["apps"];
            resources = ["deployments"];
            verbs = ["get" "patch"];
          }
        ];
      }
    ]
    ++ lib.concatMap (n:
      map (ns: {
        apiVersion = "rbac.authorization.k8s.io/v1";
        kind = "RoleBinding";
        metadata = {
          name = "famd";
          namespace = ns;
        };
        roleRef = {
          apiGroup = "rbac.authorization.k8s.io";
          kind = "ClusterRole";
          name = "fam-famd-read";
        };
        subjects = [
          {
            kind = "ServiceAccount";
            name = "famd";
            namespace = "fam-system";
          }
        ];
      }) ["t-${n}" "b-${n}"]) (lib.attrNames cfg.tenants);
in
  {
    fam-registry.content = registry;
    fam-builder-policy.content = builderPolicy;
    fam-famd.content = famd;
  }
  // lib.mapAttrs' (n: t: lib.nameValuePair "fam-builder-${n}" {content = mkBuilder n t;}) cfg.tenants
