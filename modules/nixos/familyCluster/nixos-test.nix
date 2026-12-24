# VM test for the family cluster's platform floor (./default.nix): the real
# module on a machine that also runs docker and nginx, like romeo.
#
#   internet  198.51.100.10 (a secondary address on the test VLAN): stands in
#             for the internet, which tenant pods must reach
#   lan       a LAN neighbour, which tenant pods must not reach
#   machine   k3s + gVisor + Traefik, nginx for *.apps.test, docker
#
# Covers: pods run under gVisor; ingress through nginx -> Traefik; every
# admission rule; tenant egress (internet yes; LAN, host ports, other tenants,
# Traefik, API no); quota; tenant RBAC; docker publishing keeps working next
# to k3s, also across a firewall restart; a k3s restart does not restart pods.
#
# Run with: nix build .#family-cluster-test -L   (needs KVM)
{
  lib,
  testers,
  dockerTools,
  busybox,
  postgresql,
  runCommand,
  fam,
}: let
  webImage = dockerTools.buildLayeredImage {
    name = "fam.local/web";
    tag = "test";
    contents = [busybox];
    config.Cmd = [
      "sh"
      "-c"
      "mkdir -p /tmp/www && echo \"hello from $HOSTNAME\" > /tmp/www/index.html && exec httpd -f -p 8080 -h /tmp/www"
    ];
  };

  # Echoes the identity headers the sign-in gateway sets.
  # Postgres refuses to run as root, and app files can't pick a user: this
  # image runs as nobody, like a real postgres image runs as postgres.
  pgImage = dockerTools.buildLayeredImage {
    name = "fam.local/pg";
    tag = "test";
    contents = [busybox postgresql dockerTools.fakeNss];
    extraCommands = "mkdir -m 1777 tmp";
    config = {
      User = "65534";
      Cmd = ["sh" "-c" "initdb -U postgres --auth=trust -D /tmp/pg >/dev/null && exec postgres -D /tmp/pg -k /tmp -c listen_addresses=*"];
    };
  };

  whoamiImage = dockerTools.buildLayeredImage {
    name = "fam.local/whoami";
    tag = "test";
    contents = [busybox];
    config.Cmd = [
      "sh"
      "-c"
      (lib.concatStringsSep " && " [
        "mkdir -p /tmp/www/cgi-bin"
        "echo ok > /tmp/www/index.html"
        "printf '#!/bin/sh\\necho Content-Type: text/plain\\necho\\necho \"user=$HTTP_X_FAM_USER groups=$HTTP_X_FAM_GROUPS email=$HTTP_X_FAM_EMAIL\"\\n' > /tmp/www/cgi-bin/who"
        "chmod +x /tmp/www/cgi-bin/who"
        "exec httpd -f -p 8080 -h /tmp/www"
      ])
    ];
  };

  # A tenant repository: built by famd from this Dockerfile.
  site = runCommand "site" {} ''
    mkdir -p $out/deploy
    cat > $out/Dockerfile <<'EOF'
    FROM 198.51.100.10:5000/busybox:latest
    RUN wget -qO- -T 5 http://198.51.100.10/ > /internet.txt
    COPY index.html /www/index.html
    CMD ["httpd", "-f", "-p", "8080", "-h", "/www"]
    EOF
    echo "site v1" > $out/index.html
    echo "port: 8080" > $out/deploy/app.yaml
  '';

  baseImage = dockerTools.buildImage {
    name = "busybox";
    tag = "latest";
    copyToRoot = [busybox];
  };

  testIssuer = fam.overrideAttrs {
    pname = "fam-testissuer";
    subPackages = ["cmd/fam-testissuer"];
    doCheck = false;
  };

  # A plain HTTP server answering "<name>" on port 80.
  webNode = name: {pkgs, ...}: {
    networking.firewall.enable = false;
    environment.systemPackages = [pkgs.curl];
    systemd.services.web = {
      wantedBy = ["multi-user.target"];
      script = ''
        mkdir -p /tmp/www && echo ${name} > /tmp/www/index.html
        exec ${pkgs.busybox}/bin/httpd -f -p 80 -h /tmp/www
      '';
    };
  };
in
  testers.runNixOSTest {
    name = "family-cluster";

    nodes = {
      internet = {pkgs, ...}: {
        imports = [(webNode "internet")];
        systemd.services.registry = {
          wantedBy = ["multi-user.target"];
          script = ''
            cat > /tmp/registry.yml <<'EOF'
            version: 0.1
            storage: {filesystem: {rootdirectory: /tmp/registry}}
            http: {addr: ":5000"}
            EOF
            exec ${pkgs.distribution}/bin/registry serve /tmp/registry.yml
          '';
        };
        systemd.services.push-base = {
          wantedBy = ["multi-user.target"];
          after = ["registry.service"];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          path = [pkgs.crane pkgs.gzip];
          script = ''
            gunzip -c ${baseImage} > /tmp/base.tar
            for _ in $(seq 1 30); do
              crane push --insecure /tmp/base.tar 127.0.0.1:5000/busybox:latest && exit 0
              sleep 1
            done
            exit 1
          '';
        };
      };
      lan = webNode "lan";

      machine = {
        nodes,
        pkgs,
        ...
      }: {
        imports = [./default.nix];

        virtualisation = {
          memorySize = 6144;
          cores = 4;
          diskSize = 12288;
          docker.enable = true;
        };

        services.bcnelson.familyCluster = {
          enable = true;
          domain = "apps.test";
          nodeIP = nodes.machine.networking.primaryIPAddress;
          package = fam;
          famd = {
            ciIssuer = "http://127.0.0.1:9900";
            ciAudience = "http://fam.apps.test";
            # The test issuer is the stand-in for Authentik too.
            oidcIssuer = "http://127.0.0.1:9900";
            secureCookies = false;
          };
          builder = {
            memory = "1Gi";
            cacheSize = "2Gi";
            extraConfig = ''
              [registry."198.51.100.10:5000"]
                http = true
                insecure = true
            '';
          };
          registrySize = "2Gi";
          # No Forgejo here: the daemon can't register, but the box it runs
          # jobs in (user, image, egress filter) is what the test checks.
          runner = {
            enable = true;
            secretFile = "/etc/fam-runner-test-secret";
            uuidFile = builtins.toFile "uuid" "00000000-0000-0000-0000-000000000000";
          };
          dnsUpstreams = ["198.51.100.10"];
          reserved = {
            memory = "1Gi";
            cpu = "500m";
          };
          nginx.enable = true;
          images = [webImage whoamiImage pgImage];
          tenants = {
            alice = {
              quota.pods = 2;
              extraHosts = ["alice.example" "*.alice.example"];
            };
            bob.members = ["alex"];
          };
        };

        services.nginx.recommendedProxySettings = true;

        # 80: nginx. 9000: a host service that pods must not reach even
        # though the LAN may.
        networking.firewall.allowedTCPPorts = [80 9000];
        networking.nftables.enable = true;
        systemd.services.host-web = {
          wantedBy = ["multi-user.target"];
          script = ''
            mkdir -p /tmp/host-www && echo host > /tmp/host-www/index.html
            exec ${pkgs.busybox}/bin/httpd -f -p 9000 -h /tmp/host-www
          '';
        };

        # Stands in for Forgejo's Actions OIDC issuer.
        systemd.services.testissuer = {
          wantedBy = ["multi-user.target"];
          serviceConfig.StateDirectory = "testissuer";
          script = "exec ${testIssuer}/bin/fam-testissuer serve --addr 127.0.0.1:9900 --issuer http://127.0.0.1:9900 --key /var/lib/testissuer/key.pem --idp-user-file /var/lib/testissuer/user.json";
        };
        networking.hosts."127.0.0.1" = ["fam.apps.test" "secret-bob.apps.test" "half-bob.apps.test"];

        # As on romeo: another runner's private home where the module would
        # put fam-runner's state.
        systemd.tmpfiles.rules = ["d /var/lib/forgejo-runner 0700 root root -"];
        environment.etc."fam-runner-test-secret".text = "0000000000000000000000000000000000000000";
        virtualisation.podman.enable = true;

        environment.variables.KUBECONFIG = "/etc/rancher/k3s/k3s.yaml";
        environment.systemPackages = [pkgs.curl pkgs.jq pkgs.conntrack-tools pkgs.git testIssuer];
      };
    };

    testScript = {nodes, ...}: let
      machineIP = nodes.machine.networking.primaryIPAddress;
      lanIP = nodes.lan.networking.primaryIPAddress;
    in ''
      import json, shlex

      def apply(obj, user=None, group=None):
          who = f"--as={user} --as-group={group or 'tenant-' + user}" if user else ""
          return f"echo {shlex.quote(json.dumps(obj))} | kubectl apply {who} -f - 2>&1"

      def ok(obj, user=None, group=None):
          return machine.succeed(apply(obj, user, group))

      def denied(obj, needle=None):
          out = machine.fail(apply(obj))
          assert needle is None or needle in out, f"expected {needle!r} in: {out}"

      def pod(ns, name, **spec_overrides):
          spec = {
              "runtimeClassName": "gvisor",
              "automountServiceAccountToken": False,
              "containers": [{
                  "name": "web",
                  "image": "fam.local/web:test",
                  "imagePullPolicy": "Never",
                  "ports": [{"containerPort": 8080}],
                  "readinessProbe": {"httpGet": {"path": "/", "port": 8080}, "periodSeconds": 1},
              }],
          }
          spec.update(spec_overrides)
          return {"apiVersion": "v1", "kind": "Pod",
                  "metadata": {"name": name, "namespace": ns, "labels": {"app": name}},
                  "spec": spec}

      def service(ns, name, **spec_overrides):
          spec = {"selector": {"app": name}, "ports": [{"port": 80, "targetPort": 8080}]}
          spec.update(spec_overrides)
          return {"apiVersion": "v1", "kind": "Service",
                  "metadata": {"name": name, "namespace": ns}, "spec": spec}

      def ingress(ns, name, host, annotations=None, **spec_overrides):
          spec = {
              "ingressClassName": "fam",
              "rules": [{"host": host, "http": {"paths": [{
                  "path": "/", "pathType": "Prefix",
                  "backend": {"service": {"name": name, "port": {"number": 80}}}}]}}],
          }
          spec.update(spec_overrides)
          meta = {"name": name + "-" + host.replace("*", "star").replace(".", "-")[:40], "namespace": ns}
          if annotations:
              meta["annotations"] = annotations
          return {"apiVersion": "networking.k8s.io/v1", "kind": "Ingress", "metadata": meta, "spec": spec}

      def via_nginx(host, node=None):
          node = node or lan
          return node.succeed(f"curl -sf --max-time 5 -H 'Host: {host}' http://${machineIP}/")

      def from_pod(ns, name, cmd):
          return f"kubectl -n {ns} exec {name} -- {cmd}"

      start_all()
      internet.succeed("ip addr add 198.51.100.10/24 dev eth1")
      machine.succeed("ip addr add 198.51.100.1/24 dev eth1")
      internet.wait_for_unit("web.service")
      lan.wait_for_unit("web.service")
      machine.wait_for_unit("host-web.service")

      with subtest("cluster and platform come up"):
          machine.wait_for_unit("k3s.service")
          machine.wait_until_succeeds("kubectl get ns t-alice t-bob", timeout=300)
          machine.wait_until_succeeds("kubectl get validatingadmissionpolicybinding fam-tenant-pods", timeout=120)
          machine.wait_until_succeeds("kubectl -n fam-system rollout status deploy/traefik --timeout=10s", timeout=300)
          machine.wait_until_succeeds("kubectl -n kube-system rollout status deploy/coredns --timeout=10s", timeout=300)

      with subtest("docker publishing works next to k3s"):
          machine.succeed("docker load < ${webImage}")
          machine.succeed("docker run -d --name dweb -p 9100:8080 fam.local/web:test")
          lan.wait_until_succeeds("curl -sf --max-time 5 http://${machineIP}:9100/ | grep hello", timeout=60)

      with subtest("tenant apps deploy and are served through nginx and Traefik"):
          for ns, user in (("t-alice", "alice"), ("t-bob", "bob")):
              ok(pod(ns, "web"))
              ok(service(ns, "web"))
              ok(ingress(ns, "web", f"web-{user}.apps.test"))
          machine.succeed("kubectl -n t-alice wait --for=condition=Ready pod/web --timeout=180s")
          machine.succeed("kubectl -n t-bob wait --for=condition=Ready pod/web --timeout=180s")
          # Each route can take Traefik ~0.5 s (its throttle) after the pod
          # is Ready: wait for both, not just the first.
          for user in ("alice", "bob"):
              lan.wait_until_succeeds(f"curl -sf --max-time 5 -H 'Host: web-{user}.apps.test' http://${machineIP}/ | grep 'hello from web'", timeout=60)
          ok(ingress("t-alice", "web", "shop.alice.example"))
          ok(ingress("t-alice", "web", "alice.example"))

      with subtest("tenant pods run under gVisor"):
          out = machine.succeed(from_pod("t-alice", "web", "dmesg"))
          assert "gVisor" in out, out

      with subtest("admission: pods"):
          denied(pod("t-alice", "plain", runtimeClassName=None), "runtimeClassName: gvisor")
          denied(pod("t-alice", "token", automountServiceAccountToken=True), "automountServiceAccountToken")
          denied(pod("t-alice", "hostpath", volumes=[{"name": "h", "hostPath": {"path": "/"}}]), "hostPath")
          denied(pod("t-alice", "hostnet", hostNetwork=True), "host namespaces")
          denied(pod("t-alice", "projected", volumes=[{"name": "t", "projected": {"sources": [
              {"serviceAccountToken": {"path": "token"}}]}}]), "service account token")

      with subtest("admission: services"):
          denied(service("t-alice", "np", type="NodePort"), "type ClusterIP")
          denied(service("t-alice", "lb", type="LoadBalancer"), "type ClusterIP")
          denied({"apiVersion": "v1", "kind": "Service",
                  "metadata": {"name": "ext", "namespace": "t-alice"},
                  "spec": {"type": "ExternalName", "externalName": "romeo.lan"}}, "type ClusterIP")
          denied(service("t-alice", "eip", externalIPs=["192.168.1.50"]), "externalIPs")

      with subtest("admission: ingresses"):
          for host in ("web-bob.apps.test", "a.web-alice.apps.test", "a.b.alice.example",
                       "evil.example", "bob.example", "*.apps.test"):
              denied(ingress("t-alice", "web", host), "ingress hosts must look like")
          # Not valid host names at all: the API server rejects them first.
          for host in ("-alice.apps.test", "*-alice.apps.test"):
              denied(ingress("t-alice", "web", host))
          denied(ingress("t-alice", "web", "x-alice.apps.test", ingressClassName="other"), "ingressClassName")
          denied(ingress("t-alice", "web", "x-alice.apps.test",
                         annotations={"traefik.ingress.kubernetes.io/router.middlewares": "kube-system-x@kubernetescrd"}),
                 "traefik annotations")

      with subtest("tenant egress"):
          alice = lambda cmd: from_pod("t-alice", "web", cmd)
          bob_ip = machine.succeed("kubectl -n t-bob get pod web -o jsonpath='{.status.podIP}'").strip()
          bob_svc = machine.succeed("kubectl -n t-bob get svc web -o jsonpath='{.spec.clusterIP}'").strip()
          machine.succeed(alice("wget -qO- -T 5 http://198.51.100.10/ | grep internet"))
          machine.succeed(alice("nslookup kubernetes.default.svc.cluster.local"))
          for url in ("http://${lanIP}/", "http://${machineIP}:9000/", "http://10.42.0.1:9000/",
                      f"http://{bob_ip}:8080/", f"http://{bob_svc}/", "http://10.43.0.80/",
                      "http://${machineIP}:80/", "https://${machineIP}:6443/"):
              machine.fail(alice(f"wget -qO- -T 5 {url}"))
          # Positive controls: the same targets answer from the LAN and from a
          # pod outside any tenant namespace, so the refusals above come from
          # the tenant policies, not from the targets being down. (Host ports
          # stay closed to every pod: that is the cni0 firewall rule.)
          lan.succeed("curl -sf --max-time 5 http://${machineIP}:9000/ | grep host")
          machine.succeed("kubectl create namespace control")
          ok(pod("control", "probe", runtimeClassName=None))
          machine.succeed("kubectl -n control wait --for=condition=Ready pod/probe --timeout=120s")
          probe = lambda cmd: from_pod("control", "probe", cmd)
          machine.succeed(probe("wget -qO- -T 5 http://${lanIP}/ | grep lan"))
          machine.fail(probe("wget -qO- -T 5 http://${machineIP}:9000/"))
          # bob's app is up and reachable from his own namespace, and his
          # ingress policy refuses everyone else (not just tenants).
          ok(pod("t-bob", "peer"))
          machine.succeed("kubectl -n t-bob wait --for=condition=Ready pod/peer --timeout=120s")
          peer = lambda cmd: from_pod("t-bob", "peer", cmd)
          # kube-router adds a new pod to its namespace's policy sets a moment
          # after the pod is Ready, so the very first connection can be
          # refused. Measure the lag rather than hide it.
          import time
          t0 = time.monotonic()
          machine.wait_until_succeeds(peer(f"wget -qO- -T 5 http://{bob_ip}:8080/ | grep hello"), timeout=30)
          print(f"new pod reached its sibling after {time.monotonic() - t0:.1f}s")
          machine.succeed(peer(f"wget -qO- -T 5 http://{bob_svc}/ | grep hello"))
          machine.fail(probe(f"wget -qO- -T 5 http://{bob_ip}:8080/"))
          machine.succeed("kubectl delete namespace control --wait=false")

      with subtest("quota"):
          ok(pod("t-alice", "second"))
          denied(pod("t-alice", "third"), "exceeded quota")

      with subtest("tenant RBAC"):
          who = "--as=alice --as-group=tenant-alice"
          machine.succeed(f"kubectl {who} -n t-alice get pods")
          machine.succeed(f"kubectl {who} -n t-alice logs web")
          machine.succeed(f"kubectl {who} -n t-alice exec web -- true")
          machine.fail(f"kubectl {who} -n t-bob get pods")
          machine.fail(f"kubectl {who} -n t-alice get secrets")
          machine.fail(f"kubectl {who} -n t-alice create deployment x --image=fam.local/web:test")
          machine.fail(f"kubectl {who} -n t-alice create endpoints x")
          machine.fail(f"kubectl {who} get namespaces")

      def firewall_diagnostics():
          for cmd in ("nft list ruleset | grep -v KUBE-SEP | head -400",
                      "curl -sk -m 3 -o /dev/null -w 'apiserver %{http_code}\\n' https://127.0.0.1:6443/livez",
                      "kubectl -n t-alice get pod web -o jsonpath='{.status.podIP}' | xargs -I{} curl -s -m 3 -o /dev/null -w 'host->pod %{http_code}\\n' http://{}:8080/",
                      "conntrack -C", "ss -s"):
              print(f"### {cmd}\n" + machine.execute(cmd + " 2>&1")[1])

      with subtest("firewall restart keeps docker and the cluster working"):
          # Several times, each while a pod is being created: kube-router
          # rewrites iptables on pod events, and a restart that interleaves
          # with that has broken the pod network before.
          for i in range(5):
              machine.succeed(f"({apply(pod('t-bob', f'churn{i}'))}) >/dev/null &")
              machine.succeed("systemctl restart nftables")
              try:
                  lan.wait_until_succeeds("curl -sf --max-time 5 http://${machineIP}:9100/ | grep hello", timeout=30)
                  lan.wait_until_succeeds("curl -sf --max-time 5 -H 'Host: web-alice.apps.test' http://${machineIP}/ | grep hello", timeout=30)
              except Exception:
                  print(f"firewall restart {i} broke serving")
                  firewall_diagnostics()
                  raise
          # A create racing a restart may not have landed: what matters is
          # that serving survived.
          machine.succeed("kubectl -n t-bob delete pod churn0 churn1 churn2 churn3 churn4 --wait=false --ignore-not-found")
          machine.fail(from_pod("t-alice", "web", "wget -qO- -T 5 http://${machineIP}:9000/"))
          machine.succeed("systemctl reload nftables")
          machine.succeed("nft list table inet fam-pod-to-host")
          machine.fail(from_pod("t-alice", "web", "wget -qO- -T 5 http://${machineIP}:9000/"))

      # --- FamilyApp controller -------------------------------------------

      def famapp(ns, name, **spec):
          full = {"image": "fam.local/web:test"}
          full.update(spec)
          return {"apiVersion": "fam.nel.family/v1alpha1", "kind": "FamilyApp",
                  "metadata": {"name": name, "namespace": ns,
                               "annotations": {"fam.nel.family/git-sha": "abc123"}},
                  "spec": full}

      def deploy(obj):
          # As CI: the deploy identity is the only one that writes FamilyApps.
          return ok(obj, "ci", "tenant-bob-deploy")

      def fa(ns, name):
          return json.loads(machine.succeed(f"kubectl -n {ns} get familyapp {name} -o json"))

      def ready(obj):
          for c in obj.get("status", {}).get("conditions", []):
              if c["type"] == "Ready":
                  return c
          return {}

      def wait_fa(ns, name, reason, timeout=120):
          seen = {}
          def check(_):
              # A failed kubectl (apiserver busy) is "not yet", not a failure.
              rc, out = machine.execute(f"kubectl -n {ns} get familyapp {name} -o json")
              if rc != 0:
                  seen["last"] = out
                  return False
              o = json.loads(out)
              c = ready(o)
              seen["last"] = c
              return c.get("observedGeneration") == o["metadata"]["generation"] and c.get("reason") == reason
          try:
              retry(check, timeout)
          except Exception:
              print(machine.succeed(f"kubectl -n {ns} get familyapp,deploy,rs,pods,ingress -o wide; kubectl -n {ns} describe pods | tail -40; journalctl -u fam-controller --no-pager | tail -30"))
              raise Exception(f"{ns}/{name} never reached {reason}: {seen.get('last')}")
          return fa(ns, name)

      with subtest("controller is running"):
          machine.wait_for_unit("fam-controller.service")
          machine.wait_until_succeeds("kubectl get crd familyapps.fam.nel.family", timeout=60)

      with subtest("a FamilyApp deploys and goes live"):
          deploy(famapp("t-bob", "blog"))
          o = wait_fa("t-bob", "blog", "Live")
          assert o["status"]["url"] == "https://blog-bob.apps.test", o["status"]
          assert o["status"]["gitSha"] == "abc123"
          print(f"first deploy: {o['status']['rolloutSeconds']}s")
          via_nginx("blog-bob.apps.test")
          pod_spec = json.loads(machine.succeed("kubectl -n t-bob get deploy blog -o json"))["spec"]["template"]["spec"]
          assert pod_spec["runtimeClassName"] == "gvisor"

      with subtest("an update rolls out quickly, with no errors for visitors"):
          lan.succeed("(for i in $(seq 1 150); do curl -s -o /dev/null --max-time 2 -w '%{http_code}\\n' -H 'Host: blog-bob.apps.test' http://${machineIP}/; sleep 0.1; done > /tmp/codes) >/dev/null 2>&1 &")
          deploy(famapp("t-bob", "blog", env={"GREETING": "v2"}))
          o = wait_fa("t-bob", "blog", "Live")
          lan.wait_until_succeeds("test $(wc -l < /tmp/codes) -ge 150", timeout=60)
          codes = lan.succeed("sort /tmp/codes | uniq -c")
          print(f"status codes during the rollout:\n{codes}")
          assert codes.split() == ["150", "200"], codes
          secs = float(o["status"]["rolloutSeconds"])
          print(f"update rollout: {secs}s")
          assert secs < 20, secs
          out = via_nginx("blog-bob.apps.test")
          assert "hello from blog" in out, out

      with subtest("a crashing release fails fast and the old one keeps serving"):
          deploy(famapp("t-bob", "blog", env={"GREETING": "v2"}, command=["sh", "-c", "exit 3"]))
          o = wait_fa("t-bob", "blog", "RolloutFailed", timeout=60)
          msg = ready(o)["message"]
          assert "exit code 3" in msg or "CrashLoopBackOff" in msg, msg
          via_nginx("blog-bob.apps.test")
          deploy(famapp("t-bob", "blog", env={"GREETING": "v3"}))
          wait_fa("t-bob", "blog", "Live")

      with subtest("FamilyApp validation"):
          denied(famapp("t-bob", "bad", env={"PORT": "1"}), "PORT is set by the platform")
          denied(famapp("t-bob", "bad", replicas=9), "spec.replicas")
          denied(famapp("t-bob", "bad", healthCheck="tcp"), "healthCheck: tcp is for access: private")
          denied(famapp("t-bob", "bad", replicas=2, volumes=[{"name": "d", "path": "/d", "size": "1Mi"}]), "at most one copy")
          deploy(famapp("t-bob", "stolen", host="web-alice.apps.test"))
          o = wait_fa("t-bob", "stolen", "Invalid", timeout=60)
          assert "ingress hosts must look like" in ready(o)["message"], ready(o)

      with subtest("humans read FamilyApps but don't write them"):
          machine.succeed("kubectl --as=bob --as-group=tenant-bob -n t-bob get familyapp blog")
          machine.fail(apply(famapp("t-bob", "blog", replicas=2), "bob"))
          machine.fail(apply(famapp("t-alice", "x"), "ci", "tenant-bob-deploy"))

      with subtest("private, paused, deleted"):
          deploy(famapp("t-bob", "blog", env={"GREETING": "v3"}, access="private"))
          wait_fa("t-bob", "blog", "Live")
          machine.wait_until_fails("kubectl -n t-bob get ingress blog", timeout=30)
          lan.wait_until_fails("curl -sf --max-time 5 -H 'Host: blog-bob.apps.test' http://${machineIP}/", timeout=10)
          deploy(famapp("t-bob", "blog", env={"GREETING": "v3"}, access="private", replicas=0))
          wait_fa("t-bob", "blog", "Paused")
          machine.succeed("kubectl -n t-bob delete familyapp blog")
          machine.wait_until_fails("kubectl -n t-bob get deploy blog", timeout=60)
          # Something that isn't HTTP (a database, a cache): an HTTP check
          # could never pass, a TCP one does.
          deploy(famapp("t-bob", "cache", access="private", healthCheck="tcp",
                        command=["sh", "-c", "while true; do echo hi | nc -l -p 8080; done"]))
          wait_fa("t-bob", "cache", "Live", timeout=120)
          ports = machine.succeed("kubectl -n t-bob get svc cache -o jsonpath='{.spec.ports[*].port}'").split()
          assert ports == ["80", "8080"], ports
          machine.succeed("kubectl -n t-bob delete familyapp cache")

      with subtest("volumes outlive their app"):
          deploy(famapp("t-bob", "notes", volumes=[{"name": "data", "path": "/data", "size": "100Mi"}]))
          wait_fa("t-bob", "notes", "Live", timeout=180)
          machine.succeed("kubectl -n t-bob exec deploy/notes -- sh -c 'echo kept > /data/f'")
          machine.succeed("kubectl -n t-bob delete familyapp notes")
          machine.wait_until_fails("kubectl -n t-bob get deploy notes", timeout=60)
          machine.succeed("kubectl -n t-bob get pvc notes-data")

      # --- sign-in through Authentik (famd's gateway) ------------------------

      def signin_as(user, *groups):
          machine.succeed(f"echo {shlex.quote(json.dumps({'preferred_username': user, 'email': user + '@example.test', 'name': user.title(), 'groups': list(groups)}))} > /var/lib/testissuer/user.json")

      def browse(url, jar, extra=""):
          # A browser: follows every redirect and keeps cookies per host.
          return machine.succeed(f"curl -s -L --max-redirs 10 -c {jar} -b {jar} -H 'Accept: text/html' {extra} -w '\\n%{{http_code}}' '{url}'")

      with subtest("apps can require sign-in, and see who signed in"):
          deploy(famapp("t-bob", "secret", image="fam.local/whoami:test",
                        auth={"mode": "required", "groups": ["fam-adults"], "publicPaths": ["/hooks"]}))
          deploy(famapp("t-bob", "half", image="fam.local/whoami:test", auth={"mode": "optional"}))
          wait_fa("t-bob", "secret", "Live")
          wait_fa("t-bob", "half", "Live")

          # Signed out: sent to sign in; scripts get a 401, not a page.
          loc = machine.succeed("curl -s -o /dev/null -w '%{redirect_url}' -H 'Accept: text/html' http://secret-bob.apps.test/cgi-bin/who")
          assert loc.startswith("http://fam.apps.test/auth/login?rd="), loc
          code = machine.succeed("curl -s -o /dev/null -w '%{http_code}' http://secret-bob.apps.test/cgi-bin/who")
          assert code == "401", code
          # publicPaths need no sign-in (httpd's own 404: it got through).
          code = machine.succeed("curl -s -o /dev/null -w '%{http_code}' http://secret-bob.apps.test/hooks/x")
          assert code == "404", code
          # optional: open to anyone, and a visitor can't claim to be someone.
          out = machine.succeed("curl -s -H 'X-Fam-User: root' -H 'X-Fam-Groups: fam-adults' http://half-bob.apps.test/cgi-bin/who")
          assert "user= groups= " in out, out

          signin_as("alex", "fam-users", "fam-adults")
          out = browse("http://secret-bob.apps.test/cgi-bin/who?x=1", "/tmp/alex")
          if not (out.endswith("200") and "user=alex groups=fam-users,fam-adults email=alex@example.test" in out):
              # The whole redirect chain, to see which hop went wrong.
              trace = machine.succeed("curl -sv -L --max-redirs 10 -c /tmp/alex-t -b /tmp/alex-t -H 'Accept: text/html' -o /dev/null 'http://secret-bob.apps.test/cgi-bin/who?x=1' 2>&1 | grep -E '^(> GET|> Host|< HTTP|< [Ll]ocation|< [Ss]et-[Cc]ookie)' || true")
              raise Exception(out + "\n" + trace)
          # The session is for that app only: half still sees no one...
          out = machine.succeed("curl -s -b /tmp/alex http://half-bob.apps.test/cgi-bin/who")
          assert "user= " in out, out
          # ...until alex signs in there, which needs no second Authentik login.
          signin_as("nobody")
          out = browse("http://half-bob.apps.test/.fam/login?rd=/cgi-bin/who", "/tmp/alex")
          assert "user=alex " in out, out

          # Not in fam-users: can't sign in to family apps at all.
          signin_as("eve", "other")
          out = browse("http://secret-bob.apps.test/cgi-bin/who", "/tmp/eve")
          assert out.endswith("403") and "Not a family app user" in out, out
          # In fam-users, but not in the app's groups.
          signin_as("kid", "fam-users", "fam-kids")
          out = browse("http://secret-bob.apps.test/cgi-bin/who", "/tmp/kid")
          assert out.endswith("403") and "only open to members of fam-adults" in out, out
          # Signing out of the app ends its session.
          browse("http://secret-bob.apps.test/.fam/logout", "/tmp/alex")
          code = machine.succeed("curl -s -o /dev/null -w '%{http_code}' -b /tmp/alex http://secret-bob.apps.test/cgi-bin/who")
          assert code == "401", code

      with subtest("family members' agents use the MCP server, signed in through famd"):
          import base64, hashlib, re, urllib.parse
          fam = "http://fam.apps.test"
          # No token: a 401 that says where to sign in (MCP's discovery).
          hdrs = machine.succeed(f"curl -s -D - -o /dev/null -X POST {fam}/mcp")
          assert " 401" in hdrs and "resource_metadata=" in hdrs, hdrs
          meta = json.loads(machine.succeed(f"curl -sf {fam}/.well-known/oauth-protected-resource"))
          assert meta["authorization_servers"] == [fam], meta
          asm = json.loads(machine.succeed(f"curl -sf {fam}/.well-known/oauth-authorization-server"))

          # The client registers, alex signs in and allows it.
          reg = json.loads(machine.succeed(f"curl -sf -X POST {asm['registration_endpoint']} -d "
              + shlex.quote(json.dumps({"client_name": "Test agent", "redirect_uris": ["http://127.0.0.1:7777/callback"]}))))
          verifier = "v" * 50
          challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
          q = urllib.parse.urlencode({"client_id": reg["client_id"], "redirect_uri": "http://127.0.0.1:7777/callback",
              "response_type": "code", "code_challenge": challenge, "code_challenge_method": "S256", "state": "s1"})
          signin_as("alex", "fam-users", "fam-adults")
          page = browse(f"{asm['authorization_endpoint']}?{q}", "/tmp/agent")
          assert "Let Test agent act as you?" in page, page
          m = re.search(r'name=req value="([^"]+)"', page)
          assert m, page
          req = m.group(1)
          loc = machine.succeed(f"curl -s -o /dev/null -w '%{{redirect_url}}' -b /tmp/agent --data-urlencode req={shlex.quote(req)} -d decision=allow {fam}/oauth/authorize")
          code = urllib.parse.parse_qs(urllib.parse.urlparse(loc).query)["code"][0]
          tok = json.loads(machine.succeed(f"curl -sf {asm['token_endpoint']} -d grant_type=authorization_code"
              f" --data-urlencode code={shlex.quote(code)} --data-urlencode client_id={shlex.quote(reg['client_id'])}"
              f" -d redirect_uri=http://127.0.0.1:7777/callback -d code_verifier={verifier}"))

          def mcp(method, params, token=tok["access_token"]):
              body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params})
              out = machine.succeed(f"curl -sf {fam}/mcp -H 'Authorization: Bearer {token}'"
                  " -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream'"
                  f" -H 'MCP-Protocol-Version: 2025-06-18' -d {shlex.quote(body)}")
              data = [l[5:] for l in out.splitlines() if l.startswith("data:")]
              return json.loads(data[0] if data else out)

          tools = [t["name"] for t in mcp("tools/list", {})["result"]["tools"]]
          for t in ("platform_guide", "list_apps", "app_status", "app_logs", "restart_app"):
              assert t in tools, tools
          r = mcp("tools/call", {"name": "list_apps", "arguments": {}})["result"]
          names = {a["name"]: a for a in r["structuredContent"]["apps"]}
          assert names["secret"]["ready"] and names["secret"]["auth"] == "required", r
          r = mcp("tools/call", {"name": "app_status", "arguments": {"app": "secret"}})["result"]
          assert r["structuredContent"]["pods"][0]["ready"], r
          r = mcp("tools/call", {"name": "app_logs", "arguments": {"app": "secret", "tail": 5}})["result"]
          assert r["structuredContent"]["pods"], r
          # Another tenant's apps are not alex's to see.
          r = mcp("tools/call", {"name": "list_apps", "arguments": {"tenant": "alice"}})["result"]
          assert r.get("isError") and "aren't a member" in json.dumps(r), r
          r = mcp("tools/call", {"name": "restart_app", "arguments": {"app": "half"}})["result"]
          assert not r.get("isError"), r
          wait_fa("t-bob", "half", "Live")
          # The CLI's Forgejo credential is for alex, and for Forgejo only.
          fj = json.loads(machine.succeed(f"curl -sf -X POST {fam}/v1/forgejo-token -H 'Authorization: Bearer {tok['access_token']}'"))
          assert fj["username"] == "alex", fj
          machine.fail(f"curl -sf {fam}/v1/me -H 'Authorization: Bearer {fj['token']}'")

      with subtest("agents read what an app stored, read-only, from inside its pod"):
          m = re.search(r"--data-image=(\S+)", machine.succeed("systemctl cat famd"))
          assert m, "famd has no --data-image"
          data_image = m.group(1)
          # An app that keeps its SQLite database open, with its last row
          # still only in the WAL (it is checkpointed when the writer closes).
          # The data helper image has sqlite3 and httpd, so it serves as one.
          guest = ("sqlite3 /data/guest.db \"pragma journal_mode=wal; create table entries(id integer primary key, message text);"
                   " insert into entries(message) values ('hello');\" >/dev/null"
                   " && { { echo \"insert into entries(message) values ('in the wal');\"; exec sleep 1000000; } | sqlite3 /data/guest.db & }"
                   " && mkdir -p /tmp/w && echo ok > /tmp/w/index.html && exec httpd -f -p 8080 -h /tmp/w")
          deploy(famapp("t-bob", "guest", image=data_image, command=["sh", "-c", guest],
                        volumes=[{"name": "data", "path": "/data", "size": "100Mi"}]))
          deploy(famapp("t-bob", "db", image="fam.local/pg:test", access="private", port=5432,
                        healthCheck="tcp", resources={"memory": "512Mi"}))
          wait_fa("t-bob", "guest", "Live", timeout=180)
          wait_fa("t-bob", "db", "Live", timeout=180)
          guest_pod = machine.succeed("kubectl -n t-bob get pod -l fam.nel.family/app=guest -o jsonpath='{.items[0].metadata.name}'")

          def tool(name, **args):
              return mcp("tools/call", {"name": name, "arguments": args})["result"]

          r = tool("data_sources", app="guest")
          assert not r.get("isError"), r
          assert [s.get("file") for s in r["structuredContent"]["sources"]] == ["/data/guest.db"], r
          # The helper reads the live database, WAL included.
          def wal_row(_):
              r = tool("query_data", app="guest", sql="select message from entries order by id")
              return not r.get("isError") and r["structuredContent"]["rows"] == [["hello"], ["in the wal"]]
          retry(wal_row, 60)
          r = tool("query_data", app="guest", sql=".tables")
          assert "entries" in r["structuredContent"].get("text", ""), r
          # Read-only, and no way out of sqlite3.
          for sql, needle in [("delete from entries", "readonly"),
                              ("attach '/tmp/x.db' as x", "safe mode"),
                              (".shell id", "safe mode")]:
              r = tool("query_data", app="guest", sql=sql)
              assert r.get("isError") and needle in json.dumps(r), (sql, r)
              assert "command terminated" not in json.dumps(r), r  # the database's own message
          r = tool("query_data", app="guest", sql="select count(*) as n from entries")
          assert r["structuredContent"]["rows"] == [["2"]], r

          # Postgres, on the app's own 127.0.0.1.
          r = tool("data_sources", app="db")
          assert r["structuredContent"]["sources"][0]["kind"] == "postgres", r
          r = tool("query_data", app="db", sql="select current_user as who, 1 + 1 as two")
          assert r["structuredContent"]["columns"] == ["who", "two"] and r["structuredContent"]["rows"] == [["postgres", "2"]], r
          r = tool("query_data", app="db", sql="create table t (x int)")
          assert r.get("isError") and "read-only transaction" in json.dumps(r), r

          # Adding the helper didn't restart the app.
          assert machine.succeed("kubectl -n t-bob get pod -l fam.nel.family/app=guest -o jsonpath='{.items[0].metadata.name}'") == guest_pod
          restarts = machine.succeed(f"kubectl -n t-bob get pod {guest_pod} -o jsonpath='{{.status.containerStatuses[0].restartCount}}'")
          assert restarts == "0", restarts
          # Only the helper, only as famd's data identity, only in its tenant.
          out = machine.fail(f"kubectl -n t-bob debug {guest_pod} --profile=baseline --image=fam.local/web:test -c poke --as=alex --as-group=tenant-bob 2>&1")
          assert "forbidden" in out, out
          out = machine.fail(f"kubectl -n t-bob debug {guest_pod} --profile=baseline --image=fam.local/web:test -c fam-data-x --as=fam-data --as-group=tenant-bob-data 2>&1")
          assert "data helper" in out, out
          out = machine.fail(f"kubectl -n t-bob debug {guest_pod} --profile=baseline --image={data_image} -c fam-data-x --as=fam-data --as-group=tenant-alice-data 2>&1")
          assert "forbidden" in out, out
          # Another tenant's data isn't the agent's to read.
          r = tool("query_data", app="guest", tenant="alice", sql="select 1")
          assert r.get("isError") and "aren't a member" in json.dumps(r), r
          machine.succeed("kubectl -n t-bob delete familyapp guest db")

      # --- famd: CI deploys ---------------------------------------------------

      def ci_token(**claims):
          base = {"repository": "bob/site", "repository_owner": "bob", "ref": "refs/heads/main",
                  "sha": "a" * 40, "run_number": "1"}
          base.update(claims)
          return machine.succeed(
              "fam-testissuer mint --key /var/lib/testissuer/key.pem --issuer http://127.0.0.1:9900"
              f" --audience http://fam.apps.test --claims {shlex.quote(json.dumps(base))}").strip()

      def fam_deploy(directory, ok=True, **claims):
          # Exactly what a CI job does: the binary comes from famd, and
          # everything goes through nginx.
          cmd = f"/tmp/fam-deploy --famd http://fam.apps.test --dir {directory} --token {ci_token(**claims)} 2>&1"
          t0 = time.monotonic()
          out = machine.succeed(cmd) if ok else machine.fail(cmd)
          print(out)
          return out, time.monotonic() - t0

      def write(path, text):
          machine.succeed(f"mkdir -p $(dirname {path}) && printf %s {shlex.quote(text)} > {path}")

      def dockerfile_repo(name, *runs):
          d = f"/tmp/{name}"
          write(f"{d}/Dockerfile", "FROM 198.51.100.10:5000/busybox:latest\n" + "".join(f"RUN {r}\n" for r in runs)
                + 'CMD ["httpd", "-f", "-p", "8080", "-h", "/"]\n')
          write(f"{d}/deploy/app.yaml", "port: 8080\n")
          return d

      import time
      with subtest("famd is up and serves fam-deploy"):
          internet.wait_for_unit("push-base.service")
          machine.wait_for_unit("testissuer.service")
          machine.wait_for_unit("famd.service")
          machine.wait_until_succeeds("curl -sf http://fam.apps.test/healthz")
          machine.succeed("curl -sf -o /tmp/fam-deploy http://fam.apps.test/fam-deploy && chmod +x /tmp/fam-deploy")
          machine.wait_until_succeeds("kubectl -n b-bob rollout status deploy/buildkitd --timeout=10s", timeout=300)
          machine.wait_until_succeeds("kubectl -n fam-system rollout status deploy/registry --timeout=10s", timeout=300)
          rc = machine.succeed("kubectl -n b-bob get pods -l app.kubernetes.io/name=buildkitd -o jsonpath='{.items[0].spec.runtimeClassName}'")
          assert rc == "gvisor", rc

      with subtest("a CI deploy builds, pushes, applies and goes live"):
          machine.succeed("cp -r ${site} /tmp/site && chmod -R u+w /tmp/site")
          out, secs = fam_deploy("/tmp/site")
          print(f"cold build + deploy: {secs:.1f}s")
          assert "deploy succeeded" in out and "https://site-bob.apps.test" in out, out
          assert "site v1" in via_nginx("site-bob.apps.test")
          machine.succeed("kubectl -n t-bob exec deploy/site -- grep internet /internet.txt")
          img = machine.succeed("kubectl -n t-bob get familyapp site -o jsonpath='{.spec.image}'")
          assert img.startswith("registry.fam.internal/bob/site@sha256:"), img

      with subtest("a config-only change reuses the image"):
          write("/tmp/site/deploy/app.yaml", "port: 8080\nenv:\n  GREETING: hi\n")
          out, secs = fam_deploy("/tmp/site", run_number="2")
          print(f"config-only deploy: {secs:.1f}s")
          assert "reusing the image" in out, out
          assert secs < 15, secs

      with subtest("a code change rebuilds on a warm cache"):
          write("/tmp/site/index.html", "site v2\n")
          out, secs = fam_deploy("/tmp/site", run_number="3")
          print(f"warm rebuild + deploy: {secs:.1f}s")
          assert "(cached)" in out, out
          assert secs < 30, secs
          assert "site v2" in via_nginx("site-bob.apps.test")

      with subtest("an older run cannot replace a newer one"):
          out, _ = fam_deploy("/tmp/site", ok=False, run_number="2")
          assert "superseded" in out, out
          assert "site v2" in via_nginx("site-bob.apps.test")

      with subtest("the family runner's jobs reach famd and the internet, nothing else"):
          as_runner = "runuser -u fam-runner -- "
          machine.wait_for_unit("user@1011.service")
          # The daemon gets as far as Forgejo (absent here), not stuck on its
          # own state directory.
          machine.wait_until_succeeds("journalctl -u forgejo-runner-family | grep -q 'Starting Forgejo Runner'", timeout=60)
          machine.fail("journalctl -u forgejo-runner-family | grep -E 'status=200/CHDIR|fam-ci-image.*(Error|denied)'")
          # The daemon's own traffic, and anything else the user runs.
          machine.succeed(as_runner + "curl -sf -m 5 http://198.51.100.10/")
          machine.succeed(as_runner + "curl -sf -m 5 http://127.0.0.1:8490/healthz")
          for target in ("http://${lanIP}/", "http://${machineIP}:9000/", "http://127.0.0.1:9900/jwks", "http://127.0.0.1:80/"):
              machine.fail(as_runner + f"curl -sf -m 5 {target}")

          # A real job container, as fam-runner's rootless Podman runs one.
          podman = as_runner + "env XDG_RUNTIME_DIR=/run/user/1011 podman "
          image = machine.succeed("systemctl show -p ExecStartPre forgejo-runner-family | grep -o '/nix/store/[^ ]*fam-ci-image'").strip()
          machine.succeed(f"systemctl start user@1011.service && {as_runner} {image}")
          ref = machine.succeed(podman + "images --format '{{.Repository}}:{{.Tag}}' | grep fam.local/ci").strip()

          # The commit comes over git by SHA, as from Forgejo.
          machine.succeed(
              "rm -rf /srv/git && mkdir -p /srv/git/bob && cp -r /tmp/site /tmp/ci-src && cd /tmp/ci-src"
              " && echo 'site from ci' > index.html && rm -rf .git && git init -q -b main && git add -A"
              " && git -c user.email=t@t -c user.name=t commit -qm ci"
              " && git clone -q --bare . /srv/git/bob/site.git"
              " && git -C /srv/git/bob/site.git config uploadpack.allowAnySHA1InWant true"
              # The job's root is fam-runner on the host: owning the repo
              # keeps git's safe.directory check quiet.
              " && chown -R fam-runner /srv/git")
          sha = machine.succeed("git -C /tmp/ci-src rev-parse HEAD").strip()
          tok = ci_token(run_number="10", sha=sha)
          out = machine.succeed(podman + f"run --rm -v /srv/git:/srv/git:ro"
              f" -e FAMD_URL=http://host.containers.internal:8490 -e FAM_AUDIENCE=http://fam.apps.test"
              f" -e GITHUB_SERVER_URL=file:///srv/git -e GITHUB_REPOSITORY=bob/site -e GITHUB_SHA={sha}"
              f" {ref} fam-deploy --token {tok} 2>&1")
          print(out)
          assert "deploy succeeded" in out, out
          assert "site from ci" in via_nginx("site-bob.apps.test")
          # Inside the job, too: no LAN, no romeo services.
          for target in ("http://${lanIP}/", "http://host.containers.internal:9000/", "http://host.containers.internal:80/"):
              machine.fail(podman + f"run --rm {ref} wget -q -T 5 -O- {target}")

      with subtest("tokens that may not deploy are refused"):
          for claims, needle in (({"ref": "refs/heads/dev"}, "only pushes to main"),
                                 ({"repository": "eve/x", "repository_owner": "eve"}, "not a family cluster tenant")):
              out, _ = fam_deploy("/tmp/site", ok=False, **claims)
              assert needle in out, out
          machine.fail("curl -sf -X POST http://fam.apps.test/v1/deploy")

      with subtest("build failures come back with the step's output"):
          d = dockerfile_repo("broken", "echo about to fail && false")
          out, _ = fam_deploy(d, ok=False, repository="bob/broken")
          assert "build failed" in out and "about to fail" in out, out

      with subtest("RUN steps reach the internet but not the LAN, romeo or the registry"):
          for target in ("http://${lanIP}/", "http://${machineIP}:9000/", "http://10.43.0.81:5000/v2/"):
              d = dockerfile_repo("probe", f"wget -qO- -T 5 {target}")
              out, _ = fam_deploy(d, ok=False, repository="bob/probe")
              assert "build failed" in out, out

      with subtest("tenant apps cannot reach the registry, or use another tenant's image"):
          machine.fail(from_pod("t-alice", "web", "wget -qO- -T 5 http://10.43.0.81:5000/v2/"))
          deploy(famapp("t-bob", "thief", image="registry.fam.internal/alice/x@sha256:" + "0" * 64))
          o = wait_fa("t-bob", "thief", "Invalid", timeout=60)
          assert "belongs to another tenant" in ready(o)["message"], ready(o)

      with subtest("k3s restart does not restart pods"):
          uid = machine.succeed("kubectl -n t-alice get pod web -o jsonpath='{.metadata.uid}'")
          machine.succeed("systemctl restart k3s")
          machine.wait_for_unit("k3s.service")
          lan.wait_until_succeeds("curl -sf --max-time 5 -H 'Host: web-alice.apps.test' http://${machineIP}/ | grep hello", timeout=120)
          machine.wait_until_succeeds("kubectl -n t-alice get pod web", timeout=60)
          assert uid == machine.succeed("kubectl -n t-alice get pod web -o jsonpath='{.metadata.uid}'")
          restarts = machine.succeed("kubectl -n t-alice get pod web -o jsonpath='{.status.containerStatuses[0].restartCount}'").strip()
          assert restarts == "0", restarts
    '';
  }
