{ config, lib, pkgs, ... }:

# sierra-desktops: sierra's two monitors as two virtual desktops on this
# machine, over the home tailnet.
#
#   sierra-desktops start    # add "Sierra L" / "Sierra R", connect, switch there
#   sierra-desktops stop     # disconnect, remove both desktops
#   sierra-desktops status
#
# sierra runs one KRDP server per monitor, on 3390 (left) and 3391 (right)
# (nixos/sierra/remote-desktop.nix); KRDP has no RDP multi-monitor support,
# so one connection per screen is how each gets its own full-resolution
# stream. Each connection is a FreeRDP window with its own WM class, and a
# KWin script puts each one, full screen, on its own virtual desktop, which
# it creates at the end of the desktop list (after Left/Main/Right, which
# adaptive-workspaces manages and leaves desktops past the third alone). The
# KWin script stays loaded while connected, so a window that reconnects lands
# in the same place.
#
# The connections go through sidetail's home-tailnet SOCKS5 proxy (this
# machine's own Tailscale is the work tailnet), so sierra sees this machine's
# sidetail node, and the login is that node's Tailscale grant
# (nel.family/cap/krdp, tailscale-acl.hujson); the password is ignored.
#
# Each FreeRDP runs as a transient user unit (sierra-rdp-left/-right), so
# `stop` doesn't have to track PIDs and its log is in the journal:
#   journalctl --user -u sierra-rdp-left -u sierra-rdp-right
#
# Keyboard grab is off (-grab-keyboard): KWin's shortcuts, and so switching
# desktops, keep working on this machine while a sierra window has focus. The
# cost is that Meta and similar shortcuts go here, not to sierra.
let
  socks = config.services.sidetail.socks5.default
    or (throw "sierra-desktops needs services.sidetail.socks5.default (see firefox-home-tailnet.nix)");

  # Must match nixos/sierra/remote-desktop.nix's perMonitorServers.
  sides = {
    left = { port = 3390; desktop = "Sierra L"; };
    right = { port = 3391; desktop = "Sierra R"; };
  };

  freerdp = config.lib.nixGL.wrap pkgs.freerdp;

  # Kept loaded while connected. KWin lower-cases resourceClass.
  setupScript = pkgs.writeText "sierra-desktops-setup.js" ''
    const SIDES = ${builtins.toJSON (lib.mapAttrs' (side: s: lib.nameValuePair "sierra-${side}" s.desktop) sides)};

    function desktopNamed(name) {
      for (const d of workspace.desktops) if (d.name === name) return d;
      workspace.createDesktop(workspace.desktops.length, name);
      for (const d of workspace.desktops) if (d.name === name) return d;
      return null;
    }

    function place(w) {
      const name = SIDES[w.resourceClass] || SIDES[w.resourceName];
      if (!name) return;
      const d = desktopNamed(name);
      if (!d) return;
      w.desktops = [d];
      w.fullScreen = true;
      if (name === SIDES["sierra-left"]) workspace.currentDesktop = d;
    }

    for (const name of Object.values(SIDES)) desktopNamed(name);
    for (const w of workspace.windowList()) place(w);
    workspace.windowAdded.connect(place);
  '';

  # Removing a desktop moves anything still on it to a neighbour.
  teardownScript = pkgs.writeText "sierra-desktops-teardown.js" ''
    const NAMES = ${builtins.toJSON (lib.mapAttrsToList (_: s: s.desktop) sides)};
    const doomed = workspace.desktops.filter(d => NAMES.includes(d.name));
    for (const d of doomed) workspace.removeDesktop(d);
  '';

  connectCommands = lib.concatStrings (lib.mapAttrsToList
    (side: s: ''
      systemd-run --user --quiet --collect --unit=sierra-rdp-${side} \
        "''${envargs[@]}" \
        ${lib.getExe' freerdp "xfreerdp"} \
          "/v:$host:${toString s.port}" /proxy:socks5://${socks} \
          /u:bcnelson /p:x /cert:tofu \
          /f /smart-sizing /network:lan -grab-keyboard \
          /wm-class:sierra-${side} "/title:sierra ${side}" \
          /log-level:WARN
    '')
    sides);

  units = lib.concatMapStringsSep " " (side: "sierra-rdp-${side}") (lib.attrNames sides);

  sierraDesktops = pkgs.writeShellApplication {
    name = "sierra-desktops";
    # systemd-run/systemctl come from the host, to match its user manager.
    runtimeInputs = [ pkgs.glib pkgs.coreutils pkgs.gnused ];
    text = ''
      # sierra's tailnet address (tailscale-acl.hujson "sierra"). The
      # MagicDNS name is sierra-2; the address is what the grant names.
      host="''${SIERRA_HOST:-100.92.32.99}"

      kwin() {
        gdbus call --session --dest org.kde.KWin "$@"
      }

      unload() {
        kwin --object-path /Scripting --method org.kde.kwin.Scripting.unloadScript "$1" >/dev/null
      }

      # loadScript returns "(int32 N,)"; Plasma 6 exposes it as /Scripting/ScriptN.
      run_script() {
        local file=$1 name=$2 id
        unload "$name"
        id="$(kwin --object-path /Scripting --method org.kde.kwin.Scripting.loadScript "$file" "$name" | sed -E 's/[^0-9-]*(-?[0-9]+).*/\1/')"
        if [ -z "$id" ] || [ "$id" -lt 0 ]; then
          echo "sierra-desktops: KWin refused to load $name" >&2
          exit 1
        fi
        kwin --object-path "/Scripting/Script$id" --method org.kde.kwin.Script.run >/dev/null
      }

      stop_units() {
        # shellcheck disable=SC2086
        systemctl --user stop ${units} 2>/dev/null || true
        # shellcheck disable=SC2086
        systemctl --user reset-failed ${units} 2>/dev/null || true
      }

      case "''${1:-}" in
        start)
          # The user manager doesn't necessarily have the session's display
          # variables; hand over whichever this shell has.
          envargs=()
          for v in DISPLAY WAYLAND_DISPLAY XAUTHORITY; do
            if [ -n "''${!v:-}" ]; then envargs+=("--setenv=$v"); fi
          done
          stop_units
          run_script ${setupScript} sierra-desktops
          ${connectCommands}
          echo "connecting to sierra ($host) on desktops ${lib.concatMapStringsSep " and " (s: s.desktop) (lib.attrValues sides)}"
          echo "logs: journalctl --user -u ${lib.concatMapStringsSep " -u " (side: "sierra-rdp-${side}") (lib.attrNames sides)}"
          ;;
        stop)
          stop_units
          unload sierra-desktops
          run_script ${teardownScript} sierra-desktops-teardown
          # run is asynchronous; give it a moment before unloading.
          sleep 1
          unload sierra-desktops-teardown
          echo "disconnected; sierra desktops removed"
          ;;
        status)
          # shellcheck disable=SC2086
          systemctl --user --no-pager --lines=5 status ${units} || true
          ;;
        *)
          echo "usage: sierra-desktops start|stop|status" >&2
          exit 2
          ;;
      esac
    '';
  };
in
{
  imports = [ ./sidetail.nix ];

  home.packages = [ freerdp sierraDesktops ];
}
