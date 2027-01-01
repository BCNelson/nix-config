{ pkgs, lib, ... }:
let
  zonefile = pkgs.writeTextFile {
    name = "dns-zonefile";
    text = ''
      recipes.nel.family A 192.168.3.7
      h.b.nel.family A 192.168.3.7
      media.nel.family A 192.168.3.7
      nel.family A 192.168.3.7
      social.nel.family A 192.168.3.7
      bot.nel.family A 192.168.3.7
      audiobooks.nel.family A 192.168.3.7
      books.nel.family A 192.168.3.7
      changedetection.nel.family A 192.168.3.7
      rom.nel.family A 192.168.3.7
      nixcache.nel.family A 192.168.3.7
      gym.nel.family A 192.168.3.7
      nutrition.nel.family A 192.168.3.7
      tendant.nel.family A 192.168.3.7
      prm.nel.family A 192.168.3.7
      tube.nel.family A 192.168.3.7
      links.nel.family A 192.168.3.7
      silo.nel.family A 192.168.3.7
      games.nel.family A 192.168.3.7
      fray.nel.family A 192.168.3.7
    '';
    destination = "/localOverride";
  };

in
{
  services.unbound = {
    enable = true;
    settings = {
      server = {
        module-config = ''"respip validator iterator"'';
        interface = [
          "127.0.0.1@53"
          "::1@53"
          "192.168.3.7@53"
        ];
        do-ip6 = "yes";
        access-control = [
          "127.0.0.1/32 allow"
          "192.168.0.0/16 allow"
          "10.0.0.0/8 allow"
          "fc00::/7 allow"
          "::1/128 allow"
        ];
        use-syslog = "yes";
        local-zone = [
          ''"atlas.h.b.nel.family" redirect''
          ''"hypnos.h.b.nel.family" redirect''
          ''"h.b.nel.family" redirect''
          # Hairpin Carter's portfolio apps back to romeo for LAN clients
          # (bulbasaur's ufw blocks direct LAN access, so traffic must go via
          # romeo's reverse proxy). "redirect" answers every *.cwnel.com name.
          ''"cwnel.com" redirect''
        ];
        local-data = [
          ''"atlas.h.b.nel.family. IN A 192.168.3.7"''
          ''"h.b.nel.family. IN A 192.168.3.7"''
          ''"cwnel.com. IN A 192.168.3.7"''
        ];
        serve-expired = "yes";
      };
      rpz = {
        name = "nel.family";
        zonefile = "${zonefile}/localOverride";
        rpz-log = "yes";
        rpz-log-name = "hairpin";
      };
    };
  };
  networking.networkmanager.dns = lib.mkForce "none";
  services.resolved.enable = lib.mkForce false;
  networking.firewall = {
    enable = true;
    allowedUDPPorts = [ 53 ];
  };
}
