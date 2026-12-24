# Kubernetes objects for the family cluster, as services.k3s.manifests
# entries (k3s applies everything in its manifests directory on start-up and
# whenever a file changes).
#
# Deleting an entry here does NOT delete the objects it created -- k3s only
# applies. Removing a tenant therefore means `kubectl delete ns t-<name>` by
# hand after the rebuild.
{
  cfg,
  lib,
  traefikImage,
  dataImageRef,
  ...
}: let
  tenantLabel = "fam.nel.family/tenant";
  hostsAnnotation = "fam.nel.family/hosts";
  ingressClass = "fam";
  # Kept in step with gateway.IdentityHeaders (pkgs/fam/internal/gateway).
  identityHeaders = ["X-Fam-User" "X-Fam-Email" "X-Fam-Name" "X-Fam-Groups"];

  # Policies apply to every namespace carrying the tenant label; system
  # namespaces never carry it.
  tenantNamespaces = {
    matchExpressions = [
      {
        key = tenantLabel;
        operator = "Exists";
      }
    ];
  };

  mkPolicy = {
    name,
    resources,
    validations,
    variables ? [],
  }: [
    {
      apiVersion = "admissionregistration.k8s.io/v1";
      kind = "ValidatingAdmissionPolicy";
      metadata.name = name;
      spec = {
        failurePolicy = "Fail";
        matchConstraints = {
          namespaceSelector = tenantNamespaces;
          resourceRules = [
            (resources
              // {
                operations = ["CREATE" "UPDATE"];
              })
          ];
        };
        inherit variables validations;
      };
    }
    {
      apiVersion = "admissionregistration.k8s.io/v1";
      kind = "ValidatingAdmissionPolicyBinding";
      metadata.name = name;
      spec = {
        policyName = name;
        validationActions = ["Deny"];
      };
    }
  ];

  # --- platform -------------------------------------------------------------

  platform = [
    {
      apiVersion = "v1";
      kind = "Namespace";
      metadata = {
        name = "fam-system";
        labels."pod-security.kubernetes.io/enforce" = "baseline";
      };
    }
    {
      apiVersion = "node.k8s.io/v1";
      kind = "RuntimeClass";
      metadata.name = "gvisor";
      handler = "runsc";
      # The sandbox (Sentry + Gofer) costs memory and CPU on top of the app;
      # counting it here keeps quotas and the node's allocatable honest.
      overhead.podFixed = {
        memory = "64Mi";
        cpu = "50m";
      };
    }
    {
      # What tenants can do in their own namespace, before the FamilyApp
      # controller exists: look at everything except Secrets, read logs, exec
      # and port-forward into pods, delete pods (restart). Deliberately no
      # write on Deployments/Services/Endpoints: those are the controller's.
      apiVersion = "rbac.authorization.k8s.io/v1";
      kind = "ClusterRole";
      metadata.name = "fam-tenant";
      rules = [
        {
          apiGroups = ["" "apps" "batch" "networking.k8s.io" "discovery.k8s.io" "policy" "autoscaling"];
          resources = [
            "pods"
            "pods/log"
            "services"
            "endpoints"
            "endpointslices"
            "configmaps"
            "persistentvolumeclaims"
            "events"
            "resourcequotas"
            "limitranges"
            "deployments"
            "replicasets"
            "statefulsets"
            "jobs"
            "cronjobs"
            "ingresses"
            "networkpolicies"
            "poddisruptionbudgets"
          ];
          verbs = ["get" "list" "watch"];
        }
        {
          apiGroups = [""];
          resources = ["pods/exec" "pods/portforward" "pods/attach"];
          verbs = ["create" "get"];
        }
        {
          apiGroups = [""];
          resources = ["pods"];
          verbs = ["delete"];
        }
        {
          apiGroups = ["events.k8s.io"];
          resources = ["events"];
          verbs = ["get" "list" "watch"];
        }
        {
          # Read only: FamilyApps change through git (CI's deploy identity,
          # crd.nix), not by hand.
          apiGroups = ["fam.nel.family"];
          resources = ["familyapps"];
          verbs = ["get" "list" "watch"];
        }
      ];
    }
    {
      # famd's data access (query_data, `fam data`), as fam-data in a
      # tenant's -data group: add the data helper to an app's pod and run
      # it. fam-tenant-ephemeral (below) holds the helper to its image.
      apiVersion = "rbac.authorization.k8s.io/v1";
      kind = "ClusterRole";
      metadata.name = "fam-tenant-data";
      rules = [
        {
          apiGroups = [""];
          resources = ["pods"];
          verbs = ["get" "list"];
        }
        {
          apiGroups = [""];
          resources = ["pods/ephemeralcontainers"];
          verbs = ["get" "patch" "update"];
        }
        {
          # get: exec over WebSocket is an HTTP GET.
          apiGroups = [""];
          resources = ["pods/exec"];
          verbs = ["create" "get"];
        }
      ];
    }
  ];

  # --- ingress (Traefik) ----------------------------------------------------

  traefikLabels."app.kubernetes.io/name" = "traefik";
  traefik = [
    {
      apiVersion = "networking.k8s.io/v1";
      kind = "IngressClass";
      metadata.name = ingressClass;
      spec.controller = "traefik.io/ingress-controller";
    }
    {
      apiVersion = "v1";
      kind = "ServiceAccount";
      metadata = {
        name = "traefik";
        namespace = "fam-system";
      };
    }
    {
      apiVersion = "rbac.authorization.k8s.io/v1";
      kind = "ClusterRole";
      metadata.name = "fam-traefik";
      rules = [
        {
          apiGroups = [""];
          resources = ["services" "secrets" "nodes"];
          verbs = ["get" "list" "watch"];
        }
        {
          apiGroups = ["discovery.k8s.io"];
          resources = ["endpointslices"];
          verbs = ["get" "list" "watch"];
        }
        {
          apiGroups = ["networking.k8s.io"];
          resources = ["ingresses" "ingressclasses"];
          verbs = ["get" "list" "watch"];
        }
        {
          apiGroups = ["networking.k8s.io"];
          resources = ["ingresses/status"];
          verbs = ["update"];
        }
      ];
    }
    {
      apiVersion = "rbac.authorization.k8s.io/v1";
      kind = "ClusterRoleBinding";
      metadata.name = "fam-traefik";
      roleRef = {
        apiGroup = "rbac.authorization.k8s.io";
        kind = "ClusterRole";
        name = "fam-traefik";
      };
      subjects = [
        {
          kind = "ServiceAccount";
          name = "traefik";
          namespace = "fam-system";
        }
      ];
    }
    {
      apiVersion = "apps/v1";
      kind = "Deployment";
      metadata = {
        name = "traefik";
        namespace = "fam-system";
      };
      spec = {
        replicas = 1;
        selector.matchLabels = traefikLabels;
        template = {
          metadata.labels = traefikLabels;
          spec = {
            serviceAccountName = "traefik";
            containers = [
              {
                name = "traefik";
                image = "${traefikImage.imageName}:${traefikImage.imageTag}";
                imagePullPolicy = "Never";
                args = [
                  "--entryPoints.web.address=:8000"
                  # Only nginx on the host talks to Traefik, and host-to-pod
                  # traffic arrives from cni0's address. Tenant pods cannot
                  # reach Traefik at all (10.0.0.0/8 is blocked to them).
                  "--entryPoints.web.forwardedHeaders.trustedIPs=10.42.0.1/32"
                  "--providers.kubernetesingress=true"
                  "--providers.kubernetesingress.ingressclass=${ingressClass}"
                  "--providers.kubernetesingress.allowExternalNameServices=false"
                  # Default 2s: how long a new app's route, or a rollout's
                  # endpoint change, waits before Traefik applies it.
                  "--providers.providersThrottleDuration=500ms"
                  # Every request first loses any X-Fam-* header a client
                  # sent, then asks famd's sign-in gateway, which answers
                  # with the visitor's identity (or a redirect to sign in).
                  # See pkgs/fam/internal/gateway.
                  "--providers.file.filename=/etc/traefik/dynamic.yaml"
                  "--entryPoints.web.http.middlewares=fam-strip@file,fam-auth@file"
                  "--ping=true"
                  "--accesslog=true"
                  "--log.level=INFO"
                ];
                ports = [
                  {
                    name = "web";
                    containerPort = 8000;
                  }
                ];
                readinessProbe = {
                  httpGet = {
                    path = "/ping";
                    port = 8080;
                  };
                  periodSeconds = 2;
                };
                securityContext = {
                  allowPrivilegeEscalation = false;
                  readOnlyRootFilesystem = true;
                  runAsNonRoot = true;
                  runAsUser = 65532;
                  capabilities.drop = ["ALL"];
                };
                resources = {
                  requests = {
                    cpu = "100m";
                    memory = "128Mi";
                  };
                  limits.memory = "512Mi";
                };
                volumeMounts = [
                  {
                    name = "dynamic";
                    mountPath = "/etc/traefik";
                  }
                ];
              }
            ];
            volumes = [
              {
                name = "dynamic";
                configMap.name = "traefik-dynamic";
              }
            ];
          };
        };
      };
    }
    {
      apiVersion = "v1";
      kind = "ConfigMap";
      metadata = {
        name = "traefik-dynamic";
        namespace = "fam-system";
      };
      data."dynamic.yaml" = builtins.toJSON {
        http.middlewares = {
          fam-strip.headers.customRequestHeaders = lib.genAttrs identityHeaders (_: "");
          fam-auth.forwardAuth = {
            address = "http://${cfg.nodeIP}:${toString cfg.famd.authzPort}/v1/authz";
            # nginx's X-Forwarded-Proto/-Host (trusted from 10.42.0.1 above)
            # reach famd, so it builds https:// return addresses.
            trustForwardHeader = true;
            authResponseHeaders = identityHeaders;
          };
        };
      };
    }
    {
      apiVersion = "v1";
      kind = "Service";
      metadata = {
        name = "traefik";
        namespace = "fam-system";
      };
      spec = {
        type = "ClusterIP";
        clusterIP = cfg.ingressClusterIP;
        selector = traefikLabels;
        ports = [
          {
            name = "web";
            port = 80;
            targetPort = "web";
          }
        ];
      };
    }
    {
      # Traefik faces the internet. If it is compromised, or a tenant points
      # a selector-less Service at an arbitrary address, it can still only
      # reach tenant pods and the API server -- never the LAN.
      apiVersion = "networking.k8s.io/v1";
      kind = "NetworkPolicy";
      metadata = {
        name = "traefik-egress";
        namespace = "fam-system";
      };
      spec = {
        podSelector.matchLabels = traefikLabels;
        policyTypes = ["Egress"];
        egress = [
          {to = [{namespaceSelector = tenantNamespaces;}];}
          {
            to = [{ipBlock.cidr = "${cfg.nodeIP}/32";}];
            ports = [
              {
                protocol = "TCP";
                port = 6443;
              }
              {
                # famd's sign-in gateway (forwardAuth)
                protocol = "TCP";
                port = cfg.famd.authzPort;
              }
            ];
          }
        ];
      };
    }
  ];

  # --- admission policies ---------------------------------------------------

  admission =
    mkPolicy {
      name = "fam-tenant-pods";
      resources = {
        apiGroups = [""];
        apiVersions = ["v1"];
        resources = ["pods"];
      };
      validations = [
        {
          expression = "object.spec.?runtimeClassName.orValue('') == 'gvisor'";
          message = "pods in tenant namespaces must set runtimeClassName: gvisor";
        }
        {
          # No API credentials inside tenant pods, neither the automatic
          # mount nor a hand-written projected token.
          expression = ''
            object.spec.?automountServiceAccountToken.orValue(true) == false &&
            object.spec.?volumes.orValue([]).all(v,
              !has(v.projected) || v.projected.?sources.orValue([]).all(s, !has(s.serviceAccountToken)))
          '';
          message = "tenant pods must set automountServiceAccountToken: false and mount no service account token";
        }
      ];
    }
    ++ mkPolicy {
      # The pods policy doesn't see ephemeral containers: they're added
      # through a subresource. Only the platform's data helper may be.
      name = "fam-tenant-ephemeral";
      resources = {
        apiGroups = [""];
        apiVersions = ["v1"];
        resources = ["pods/ephemeralcontainers"];
      };
      validations = [
        {
          expression = "object.spec.?ephemeralContainers.orValue([]).all(c, c.image == '${dataImageRef}' && c.name.startsWith('fam-data'))";
          message = "tenant pods may only get the platform's data helper as an ephemeral container";
        }
      ];
    }
    ++ mkPolicy {
      name = "fam-tenant-services";
      resources = {
        apiGroups = [""];
        apiVersions = ["v1"];
        resources = ["services"];
      };
      validations = [
        {
          # NodePort/LoadBalancer would bypass nginx; ExternalName would let
          # Traefik proxy to any host name.
          expression = "object.spec.?type.orValue('ClusterIP') == 'ClusterIP'";
          message = "tenant services must be type ClusterIP";
        }
        {
          # CVE-2020-8554: externalIPs intercepts traffic to that address
          # from every pod and the node itself.
          expression = "object.spec.?externalIPs.orValue([]).size() == 0";
          message = "tenant services may not set externalIPs";
        }
      ];
    }
    ++ mkPolicy {
      name = "fam-tenant-ingresses";
      resources = {
        apiGroups = ["networking.k8s.io"];
        apiVersions = ["v1"];
        resources = ["ingresses"];
      };
      variables = [
        {
          name = "suffix";
          expression = "'-' + namespaceObject.metadata.labels['${tenantLabel}'] + '.${cfg.domain}'";
        }
        {
          name = "extra";
          expression = "namespaceObject.metadata.?annotations[?'${hostsAnnotation}'].orValue('').split(',').filter(h, h != '')";
        }
      ];
      validations = [
        {
          expression = "object.spec.?ingressClassName.orValue('') == '${ingressClass}'";
          message = "tenant ingresses must set ingressClassName: ${ingressClass}";
        }
        {
          expression = "!has(object.spec.defaultBackend)";
          message = "tenant ingresses may not set a defaultBackend";
        }
        {
          # Either <app>-<tenant>.<domain> (one label, no dots, before the
          # suffix), an exact extraHosts entry, or one label in front of a
          # "*.example.com" entry.
          expression = ''
            object.spec.?rules.orValue([]).all(r, has(r.host) && (
              (r.host.endsWith(variables.suffix) && r.host.size() > variables.suffix.size() &&
               !r.host.substring(0, r.host.size() - variables.suffix.size()).contains('.') &&
               !r.host.contains('*')) ||
              variables.extra.exists(h, h == r.host ||
                (h.startsWith('*.') && !r.host.contains('*') && r.host.endsWith(h.substring(1)) &&
                 r.host.size() > h.size() - 1 &&
                 !r.host.substring(0, r.host.size() - h.size() + 1).contains('.')))))
          '';
          messageExpression = "'ingress hosts must look like <app>' + variables.suffix + ' or be one of the tenant extra hosts'";
        }
        {
          expression = "object.spec.?rules.orValue([]).all(r, r.?http.paths.orValue([]).all(p, has(p.backend.service)))";
          message = "tenant ingress backends must be services";
        }
        {
          # Traefik annotations can attach middlewares from other namespaces
          # or change routing in ways the platform does not vet.
          expression = "!object.metadata.?annotations.orValue({}).exists(k, k.contains('traefik'))";
          message = "tenant ingresses may not carry traefik annotations";
        }
      ];
    };

  # --- tenants --------------------------------------------------------------

  mkTenant = name: t: let
    ns = "t-${name}";
  in [
    {
      apiVersion = "v1";
      kind = "Namespace";
      metadata = {
        name = ns;
        labels = {
          ${tenantLabel} = name;
          "pod-security.kubernetes.io/enforce" = "baseline";
          "pod-security.kubernetes.io/warn" = "restricted";
          "pod-security.kubernetes.io/audit" = "restricted";
        };
        annotations.${hostsAnnotation} = lib.concatStringsSep "," t.extraHosts;
      };
    }
    {
      apiVersion = "v1";
      kind = "ResourceQuota";
      metadata = {
        name = "tenant";
        namespace = ns;
      };
      spec.hard = {
        "limits.cpu" = t.quota.cpu;
        "limits.memory" = t.quota.memory;
        "requests.storage" = t.quota.storage;
        pods = toString t.quota.pods;
        "services.nodeports" = "0";
        "services.loadbalancers" = "0";
      };
    }
    {
      # Defaults so a pod without resources still fits the quota (which
      # otherwise rejects it).
      apiVersion = "v1";
      kind = "LimitRange";
      metadata = {
        name = "defaults";
        namespace = ns;
      };
      spec.limits = [
        {
          type = "Container";
          default = {
            cpu = "500m";
            memory = "256Mi";
          };
          defaultRequest = {
            cpu = "50m";
            memory = "64Mi";
          };
        }
      ];
    }
    {
      apiVersion = "networking.k8s.io/v1";
      kind = "NetworkPolicy";
      metadata = {
        name = "default-deny";
        namespace = ns;
      };
      spec = {
        podSelector = {};
        policyTypes = ["Ingress" "Egress"];
      };
    }
    {
      apiVersion = "networking.k8s.io/v1";
      kind = "NetworkPolicy";
      metadata = {
        name = "platform";
        namespace = ns;
      };
      spec = {
        podSelector = {};
        policyTypes = ["Ingress" "Egress"];
        ingress = [
          # Their own pods, and Traefik.
          {from = [{podSelector = {};}];}
          {
            from = [
              {
                namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "fam-system";
                podSelector.matchLabels = traefikLabels;
              }
            ];
          }
        ];
        egress = [
          {to = [{podSelector = {};}];}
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
      };
    }
    {
      apiVersion = "rbac.authorization.k8s.io/v1";
      kind = "RoleBinding";
      metadata = {
        name = "tenant";
        namespace = ns;
      };
      roleRef = {
        apiGroup = "rbac.authorization.k8s.io";
        kind = "ClusterRole";
        name = "fam-tenant";
      };
      subjects = [
        {
          apiGroup = "rbac.authorization.k8s.io";
          kind = "Group";
          name = "tenant-${name}";
        }
      ];
    }
    {
      apiVersion = "rbac.authorization.k8s.io/v1";
      kind = "RoleBinding";
      metadata = {
        name = "tenant-deploy";
        namespace = ns;
      };
      roleRef = {
        apiGroup = "rbac.authorization.k8s.io";
        kind = "ClusterRole";
        name = "fam-tenant-deploy";
      };
      subjects = [
        {
          apiGroup = "rbac.authorization.k8s.io";
          kind = "Group";
          name = "tenant-${name}-deploy";
        }
      ];
    }
    {
      apiVersion = "rbac.authorization.k8s.io/v1";
      kind = "RoleBinding";
      metadata = {
        name = "tenant-data";
        namespace = ns;
      };
      roleRef = {
        apiGroup = "rbac.authorization.k8s.io";
        kind = "ClusterRole";
        name = "fam-tenant-data";
      };
      subjects = [
        {
          apiGroup = "rbac.authorization.k8s.io";
          kind = "Group";
          name = "tenant-${name}-data";
        }
      ];
    }
  ];
in {
  all =
    {
      fam-platform.content = platform;
      fam-traefik.content = traefik;
      fam-admission.content = admission;
      fam-familyapp.content = import ./crd.nix;
    }
    // lib.mapAttrs' (name: t: lib.nameValuePair "fam-tenant-${name}" {content = mkTenant name t;}) cfg.tenants;
}
