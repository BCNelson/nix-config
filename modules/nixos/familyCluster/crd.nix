# The FamilyApp CustomResourceDefinition, plus what the controller (which runs
# on the host, see default.nix) needs to act: its service account, a token for
# it, and its RBAC.
#
# The schema is deliberately small: it is the whole of what a tenant can ask
# for. Everything else about how an app runs (gVisor, probes, no service
# account token, rollout strategy) is the controller's choice, not theirs.
let
  str = extra: {type = "string";} // extra;
  quantity = str {
    pattern = "^[0-9]+(\\.[0-9]+)?(m|k|Ki|M|Mi|G|Gi)?$";
    maxLength = 16;
  };
  dnsLabel = str {
    pattern = "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$";
    maxLength = 30;
  };
  strings = max: {
    type = "array";
    maxItems = max;
    items = str {maxLength = 4096;};
  };

  spec = {
    type = "object";
    required = ["image"];
    x-kubernetes-validations = [
      {
        # A public app is reached over HTTP through Traefik, so its health is
        # an HTTP question.
        rule = "self.?healthCheck.orValue('http') != 'tcp' || (self.?access.orValue('public') == 'private' && !has(self.healthPath))";
        message = "healthCheck: tcp is for access: private apps, without a healthPath";
      }
      {
        # Volumes are ReadWriteOnce on one node, which still lets two pods
        # mount one: two copies writing one SQLite file corrupt it.
        rule = "self.?volumes.orValue([]).size() == 0 || self.?replicas.orValue(1) <= 1";
        message = "an app with volumes runs at most one copy (replicas: 0 or 1)";
      }
    ];
    properties = {
      image = str {
        minLength = 1;
        maxLength = 512;
        description = "Container image; CI deploys pin it by digest (repo@sha256:...).";
      };
      port = {
        type = "integer";
        minimum = 1;
        maximum = 65535;
        description = "Port the app listens on (also passed as $PORT). Default 8080.";
      };
      host = str {
        maxLength = 253;
        pattern = "^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$";
        description = "Defaults to <name>-<tenant>.<domain>; anything else must be one of the tenant's extra hosts.";
      };
      access = str {
        enum = ["public" "private"];
        description = "public: served on its host. private: no ingress, reachable only inside the namespace.";
      };
      auth = {
        type = "object";
        description = "Sign-in through the platform (Authentik via famd). The app reads the visitor from X-Fam-User/-Email/-Name/-Groups.";
        properties = {
          mode = str {
            enum = ["public" "optional" "required"];
            description = "public (default): no sign-in. optional: anyone, signed-in visitors identified. required: sign-in for every page but publicPaths.";
          };
          groups = {
            type = "array";
            maxItems = 32;
            items = str {maxLength = 128;};
            description = "With required: only members of one of these Authentik groups get in.";
          };
          publicPaths = {
            type = "array";
            maxItems = 32;
            items = str {
              pattern = "^/";
              maxLength = 256;
            };
            description = "With required: path prefixes that need no sign-in (webhooks, health checks).";
          };
        };
      };
      replicas = {
        type = "integer";
        minimum = 0;
        maximum = 3;
        description = "0 pauses the app. Default 1.";
      };
      healthPath = str {
        pattern = "^/";
        maxLength = 256;
        description = "Path that answers 2xx/3xx when the app is ready. Default /.";
      };
      healthCheck = str {
        enum = ["http" "tcp"];
        description = "http (default): GET healthPath answers 2xx/3xx. tcp: the port accepts connections, for private apps that don't speak HTTP (databases, caches).";
      };
      command = strings 64;
      args = strings 256;
      env = {
        type = "object";
        maxProperties = 100;
        additionalProperties = str {maxLength = 32768;};
        x-kubernetes-validations = [
          {
            rule = "self.all(k, k.matches('^[A-Za-z_][A-Za-z0-9_]*$') && k != 'PORT')";
            message = "env names must be shell-style identifiers, and PORT is set by the platform";
          }
        ];
      };
      resources = {
        type = "object";
        properties = {
          cpu = quantity;
          memory = quantity;
        };
      };
      volumes = {
        type = "array";
        maxItems = 4;
        items = {
          type = "object";
          required = ["name" "path" "size"];
          properties = {
            name = dnsLabel;
            path = str {
              pattern = "^/";
              maxLength = 256;
            };
            size = quantity;
          };
        };
        x-kubernetes-list-type = "map";
        x-kubernetes-list-map-keys = ["name"];
      };
    };
  };
in [
  {
    apiVersion = "apiextensions.k8s.io/v1";
    kind = "CustomResourceDefinition";
    metadata.name = "familyapps.fam.nel.family";
    spec = {
      group = "fam.nel.family";
      scope = "Namespaced";
      names = {
        kind = "FamilyApp";
        listKind = "FamilyAppList";
        plural = "familyapps";
        singular = "familyapp";
        shortNames = ["famapp" "fa"];
      };
      versions = [
        {
          name = "v1alpha1";
          served = true;
          storage = true;
          subresources.status = {};
          additionalPrinterColumns = [
            {
              name = "Ready";
              type = "string";
              jsonPath = ".status.conditions[?(@.type==\"Ready\")].status";
            }
            {
              name = "Reason";
              type = "string";
              jsonPath = ".status.conditions[?(@.type==\"Ready\")].reason";
            }
            {
              name = "URL";
              type = "string";
              jsonPath = ".status.url";
            }
            {
              name = "Rollout";
              type = "string";
              jsonPath = ".status.rolloutSeconds";
            }
            {
              name = "Age";
              type = "date";
              jsonPath = ".metadata.creationTimestamp";
            }
          ];
          schema.openAPIV3Schema = {
            type = "object";
            required = ["spec"];
            properties = {
              inherit spec;
              status = {
                type = "object";
                x-kubernetes-preserve-unknown-fields = true;
              };
            };
          };
        }
      ];
    };
  }
  {
    apiVersion = "v1";
    kind = "ServiceAccount";
    metadata = {
      name = "fam-controller";
      namespace = "fam-system";
    };
  }
  {
    # A long-lived token for the host-side controller, filled in by the token
    # controller. Only root on the host can read it (kubectl as cluster admin).
    apiVersion = "v1";
    kind = "Secret";
    type = "kubernetes.io/service-account-token";
    metadata = {
      name = "fam-controller-token";
      namespace = "fam-system";
      annotations."kubernetes.io/service-account.name" = "fam-controller";
    };
  }
  {
    apiVersion = "rbac.authorization.k8s.io/v1";
    kind = "ClusterRole";
    metadata.name = "fam-controller";
    rules = [
      {
        apiGroups = ["fam.nel.family"];
        resources = ["familyapps"];
        verbs = ["get" "list" "watch"];
      }
      {
        apiGroups = ["fam.nel.family"];
        resources = ["familyapps/status"];
        verbs = ["get" "update" "patch"];
      }
      {
        apiGroups = ["apps"];
        resources = ["deployments"];
        verbs = ["get" "list" "watch" "create" "update" "patch" "delete"];
      }
      {
        apiGroups = ["apps"];
        resources = ["replicasets"];
        verbs = ["get" "list" "watch"];
      }
      {
        apiGroups = [""];
        resources = ["services" "persistentvolumeclaims"];
        verbs = ["get" "list" "watch" "create" "update" "patch" "delete"];
      }
      {
        apiGroups = ["networking.k8s.io"];
        resources = ["ingresses"];
        verbs = ["get" "list" "watch" "create" "update" "patch" "delete"];
      }
      {
        apiGroups = [""];
        resources = ["pods" "namespaces"];
        verbs = ["get" "list" "watch"];
      }
      {
        apiGroups = ["" "events.k8s.io"];
        resources = ["events"];
        verbs = ["create" "patch"];
      }
    ];
  }
  {
    apiVersion = "rbac.authorization.k8s.io/v1";
    kind = "ClusterRoleBinding";
    metadata.name = "fam-controller";
    roleRef = {
      apiGroup = "rbac.authorization.k8s.io";
      kind = "ClusterRole";
      name = "fam-controller";
    };
    subjects = [
      {
        kind = "ServiceAccount";
        name = "fam-controller";
        namespace = "fam-system";
      }
    ];
  }
  {
    # CI's identity (phase 2b: a Forgejo Actions OIDC token mapped to
    # tenant-<name>-deploy) is the only one that writes FamilyApps: git is the
    # way to change what runs.
    apiVersion = "rbac.authorization.k8s.io/v1";
    kind = "ClusterRole";
    metadata.name = "fam-tenant-deploy";
    rules = [
      {
        apiGroups = ["fam.nel.family"];
        resources = ["familyapps"];
        verbs = ["get" "list" "watch" "create" "update" "patch" "delete"];
      }
    ];
  }
]
