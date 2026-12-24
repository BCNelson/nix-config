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
  testers,
  dockerTools,
  busybox,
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
      internet = webNode "internet";
      lan = webNode "lan";

      machine = {
        nodes,
        pkgs,
        ...
      }: {
        imports = [./default.nix];

        virtualisation = {
          memorySize = 4096;
          cores = 4;
          diskSize = 8192;
          docker.enable = true;
        };

        services.bcnelson.familyCluster = {
          enable = true;
          domain = "apps.test";
          nodeIP = nodes.machine.networking.primaryIPAddress;
          package = fam;
          dnsUpstreams = ["198.51.100.10"];
          reserved = {
            memory = "1Gi";
            cpu = "500m";
          };
          nginx.enable = true;
          images = [webImage];
          tenants = {
            alice = {
              quota.pods = 2;
              extraHosts = ["alice.example" "*.alice.example"];
            };
            bob = {};
          };
        };

        services.nginx.recommendedProxySettings = true;

        # 80: nginx. 9000: a host service that pods must not reach even
        # though the LAN may.
        networking.firewall.allowedTCPPorts = [80 9000];
        systemd.services.host-web = {
          wantedBy = ["multi-user.target"];
          script = ''
            mkdir -p /tmp/host-www && echo host > /tmp/host-www/index.html
            exec ${pkgs.busybox}/bin/httpd -f -p 9000 -h /tmp/host-www
          '';
        };

        environment.variables.KUBECONFIG = "/etc/rancher/k3s/k3s.yaml";
        environment.systemPackages = [pkgs.curl pkgs.jq];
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
          lan.wait_until_succeeds("curl -sf --max-time 5 -H 'Host: web-alice.apps.test' http://${machineIP}/ | grep 'hello from web'", timeout=60)
          via_nginx("web-bob.apps.test")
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

      with subtest("firewall restart keeps docker and the cluster working"):
          machine.succeed("systemctl restart firewall")
          lan.wait_until_succeeds("curl -sf --max-time 5 http://${machineIP}:9100/ | grep hello", timeout=30)
          lan.wait_until_succeeds("curl -sf --max-time 5 -H 'Host: web-alice.apps.test' http://${machineIP}/ | grep hello", timeout=30)
          machine.fail(from_pod("t-alice", "web", "wget -qO- -T 5 http://${machineIP}:9000/"))
          machine.succeed("systemctl restart firewall")
          jumps = machine.succeed("iptables -t mangle -S PREROUTING | grep -c fam-pod-to-host").strip()
          assert jumps == "1", jumps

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
              o = fa(ns, name)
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

      with subtest("volumes outlive their app"):
          deploy(famapp("t-bob", "notes", volumes=[{"name": "data", "path": "/data", "size": "100Mi"}]))
          wait_fa("t-bob", "notes", "Live", timeout=180)
          machine.succeed("kubectl -n t-bob exec deploy/notes -- sh -c 'echo kept > /data/f'")
          machine.succeed("kubectl -n t-bob delete familyapp notes")
          machine.wait_until_fails("kubectl -n t-bob get deploy notes", timeout=60)
          machine.succeed("kubectl -n t-bob get pvc notes-data")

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
