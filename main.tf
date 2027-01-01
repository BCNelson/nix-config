terraform {
  backend "s3" {
    bucket                      = "terraform-b-nel-family"
    key                         = "state.json"
    skip_credentials_validation = true
    skip_region_validation      = true
    skip_requesting_account_id  = true
    skip_s3_checksum            = true
    skip_metadata_api_check     = true
    endpoints = {
      s3 = "https://s3.us-west-000.backblazeb2.com"
    }
    region = "us-west-004"
  }

  required_providers {
    porkbun = {
      source  = "cullenmcdermott/porkbun"
      version = "0.3.0"
    }
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 4.0"
    }
  }
}

variable "porkbun_api_key" {
  type = string
}

variable "porkbun_secret_key" {
  type = string
}

variable "cloudflare_api_token" {
  type = string
}

provider "porkbun" {
  api_key    = var.porkbun_api_key
  secret_key = var.porkbun_secret_key
}

provider "cloudflare" {
  api_token = var.cloudflare_api_token
}

resource "porkbun_dns_record" "CAA_nel_family" {
  domain  = "nel.family"
  type    = "CAA"
  content = "0 issue \"letsencrypt.org;validationmethods=dns-01\""
}

resource "porkbun_dns_record" "CAA_check_nel_family" {
  domain  = "nel.family"
  name    = "check"
  type    = "CAA"
  content = "0 issue \"sectigo.com\""
}

resource "porkbun_dns_record" "CAA_rss_b_nel_family" {
  domain  = "nel.family"
  name    = "rss.b"
  type    = "CAA"
  content = "0 issue \"sectigo.com\""
}

resource "porkbun_dns_record" "CAA_monitor_nel_family" {
  domain  = "nel.family"
  name    = "monitor"
  type    = "CAA"
  content = "0 issue \"sectigo.com\""
}

resource "porkbun_dns_record" "mx10_nel_family" {
  domain  = "nel.family"
  type    = "MX"
  content = "aspmx1.migadu.com"
  prio    = 10
  ttl     = 3600
}

resource "porkbun_dns_record" "mx20_nel_family" {
  domain  = "nel.family"
  type    = "MX"
  content = "aspmx2.migadu.com"
  prio    = 20
  ttl     = 3600
}

resource "porkbun_dns_record" "nel_family_txt1" {
  domain  = "nel.family"
  type    = "TXT"
  content = "hosted-email-verify=lpbdsft1"
  ttl     = 3600
}

resource "porkbun_dns_record" "nel_family_txt2" {
  domain  = "nel.family"
  type    = "TXT"
  content = "v=spf1 include:spf.migadu.com -all"
  ttl     = 3600
}

resource "porkbun_dns_record" "_dmarc_nel_family" {
  domain  = "nel.family"
  name    = "_dmarc"
  type    = "TXT"
  content = "v=DMARC1; p=quarantine;"
  ttl     = 3600
}

# h.b    300  A  76.27.3.156
resource "porkbun_dns_record" "h_b_nel_family-A" {
  domain  = "nel.family"
  name    = "h.b"
  type    = "A"
  content = "66.118.47.137"
  ttl     = 600
}

resource "porkbun_dns_record" "nixcache_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "nixcache"
  type    = "CNAME"
  content = "h.b.nel.family"
}

# atlas.b      A  100.75.145.94
resource "porkbun_dns_record" "atlas_b_nel_family-A" {
  domain  = "nel.family"
  name    = "atlas.b"
  type    = "A"
  content = "100.75.145.94"
}
# atlas.b      AAAA  fd7a:115c:a1e0:ab12:4843:cd96:624b:915e
resource "porkbun_dns_record" "atlas_b_nel_family-AAAA" {
  domain  = "nel.family"
  name    = "atlas.b"
  type    = "AAAA"
  content = "fd7a:115c:a1e0:ab12:4843:cd96:624b:915e"
}

# hypnos.b      A  100.69.108.68
resource "porkbun_dns_record" "hypnos_b_nel_family-A" {
  domain  = "nel.family"
  name    = "hypnos.b"
  type    = "A"
  content = "100.69.108.68"
}
# hypnos.b      AAAA  fd7a:115c:a1e0:ab12:4843:cd96:6245:6c44
resource "porkbun_dns_record" "hypnos_b_nel_family-AAAA" {
  domain  = "nel.family"
  name    = "hypnos.b"
  type    = "AAAA"
  content = "fd7a:115c:a1e0:ab12:4843:cd96:6245:6c44"
}
# lima.b      A  100.70.81.130
resource "porkbun_dns_record" "lima_b_nel_family-A" {
  domain  = "nel.family"
  name    = "lima.b"
  type    = "A"
  content = "100.70.81.130"
}
# lima.b      AAAA  fd7a:115c:a1e0:ab12:4843:cd96:6246:5182
resource "porkbun_dns_record" "lima_b_nel_family-AAAA" {
  domain  = "nel.family"
  name    = "lima.b"
  type    = "AAAA"
  content = "fd7a:115c:a1e0:ab12:4843:cd96:6246:5182"
}
# poseidon.b      A  100.109.254.78
resource "porkbun_dns_record" "poseidon_b_nel_family-A" {
  domain  = "nel.family"
  name    = "poseidon.b"
  type    = "A"
  content = "100.109.254.78"
}
# poseidon.b      AAAA  fd7a:115c:a1e0:ab12:4843:cd96:626d:fe4e
resource "porkbun_dns_record" "poseidon_b_nel_family-AAAA" {
  domain  = "nel.family"
  name    = "poseidon.b"
  type    = "AAAA"
  content = "fd7a:115c:a1e0:ab12:4843:cd96:626d:fe4e"
}
# public.poseidon.b      A  74.207.249.82
resource "porkbun_dns_record" "public_poseidon_b_nel_family-A" {
  domain  = "nel.family"
  name    = "public.poseidon.b"
  type    = "A"
  content = "74.207.249.82"
}
# public.poseidon.b      AAAA  2600:3c01::f03c:92ff:fe36:3ed9
resource "porkbun_dns_record" "public_poseidon_b_nel_family-AAAA" {
  domain  = "nel.family"
  name    = "public.poseidon.b"
  type    = "AAAA"
  content = "2600:3c01::f03c:92ff:fe36:3ed9"
}
# whiskey.b      A  100.89.15.100
resource "porkbun_dns_record" "whiskey_b_nel_family-A" {
  domain  = "nel.family"
  name    = "whiskey.b"
  type    = "A"
  content = "100.89.15.100"
}
# whiskey.b      AAAA  fd7a:115c:a1e0::ad01:f64
resource "porkbun_dns_record" "whiskey_b_nel_family-AAAA" {
  domain  = "nel.family"
  name    = "whiskey.b"
  type    = "AAAA"
  content = "fd7a:115c:a1e0::ad01:f64"
}

# public.whiskey.b      A  15.204.59.201
resource "porkbun_dns_record" "public_whiskey_b_nel_family-A" {
  domain  = "nel.family"
  name    = "public.whiskey.b"
  type    = "A"
  content = "15.204.59.201"
}
# public.whiskey.b      AAAA  2604:2dc0:202:300::b6a
resource "porkbun_dns_record" "public_whiskey_b_nel_family-AAAA" {
  domain  = "nel.family"
  name    = "public.whiskey.b"
  type    = "AAAA"
  content = "2604:2dc0:202:300::b6a"
}

# romeo.b      A  100.76.49.168
resource "porkbun_dns_record" "romeo_b_nel_family-A" {
  domain  = "nel.family"
  name    = "romeo.b"
  type    = "A"
  content = "100.76.49.168"
}
# romeo.b      AAAA  fd7a:115c:a1e0:ab12:4843:cd96:624c:31a8
resource "porkbun_dns_record" "romeo_b_nel_family-AAAA" {
  domain  = "nel.family"
  name    = "romeo.b"
  type    = "AAAA"
  content = "fd7a:115c:a1e0:ab12:4843:cd96:624c:31a8"
}

resource "porkbun_dns_record" "charlie_b_nel_family-A" {
  domain  = "nel.family"
  name    = "charlie.b"
  type    = "A"
  content = "100.83.96.109"
}

resource "porkbun_dns_record" "charlie_b_nel_family-AAAA" {
  domain  = "nel.family"
  name    = "charlie.b"
  type    = "AAAA"
  content = "fd7a:115c:a1e0::2f01:607e"
}

resource "porkbun_dns_record" "tango_b_nel_family-A" {
  domain  = "nel.family"
  name    = "tango.b"
  type    = "A"
  content = "100.64.30.112"
}

resource "porkbun_dns_record" "tango_b_nel_family-AAAA" {
  domain  = "nel.family"
  name    = "tango.b"
  type    = "AAAA"
  content = "fd7a:115c:a1e0::de36:1e71"
}

resource "porkbun_dns_record" "homeassistant_b_nel_family-A" {
  domain  = "nel.family"
  name    = "homeassistant.b"
  type    = "A"
  content = "100.66.76.95"
}

resource "porkbun_dns_record" "homeassistant_b_nel_family-AAAA" {
  domain  = "nel.family"
  name    = "homeassistant.b"
  type    = "AAAA"
  content = "fd7a:115c:a1e0:ab12:4843:cd96:6242:4c5f"
}

# homeassistant.kvm      A  100.118.234.69
resource "porkbun_dns_record" "homeassistant_kvm_nel_family-A" {
  domain  = "nel.family"
  name    = "homeassistant.kvm"
  type    = "A"
  content = "100.118.234.69"
}
# homeassistant.kvm      AAAA  fd7a:115c:a1e0::4b01:ea45
resource "porkbun_dns_record" "homeassistant_kvm_nel_family-AAAA" {
  domain  = "nel.family"
  name    = "homeassistant.kvm"
  type    = "AAAA"
  content = "fd7a:115c:a1e0::4b01:ea45"
}

# ryuu.llp      A  100.73.83.164
resource "porkbun_dns_record" "ryuu_llp_nel_family-A" {
  domain  = "nel.family"
  name    = "ryuu.llp"
  type    = "A"
  content = "100.121.151.82"
}
# ryuu.llp      AAAA  fd7a:115c:a1e0:ab12:4843:cd96:6249:53a4
resource "porkbun_dns_record" "ryuu_llp_nel_family-AAAA" {
  domain  = "nel.family"
  name    = "ryuu.llp"
  type    = "AAAA"
  content = "fd7a:115c:a1e0::3201:9752"
}
# vor.ck      A  100.73.83.164
resource "porkbun_dns_record" "vor_ck_nel_family-A" {
  domain  = "nel.family"
  name    = "vor.ck"
  type    = "A"
  content = "100.73.83.164"
}
# vor.ck      AAAA  fd7a:115c:a1e0:ab12:4843:cd96:6249:53a4
resource "porkbun_dns_record" "vor_ck_nel_family-AAAA" {
  domain  = "nel.family"
  name    = "vor.ck"
  type    = "AAAA"
  content = "fd7a:115c:a1e0:ab12:4843:cd96:6249:53a4"
}

# photos      CNAME  vor.ck.nel.family.
resource "porkbun_dns_record" "photos_ck_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "photos.ck"
  type    = "CNAME"
  content = "vor.ck.nel.family"
}

# *.h.b      CNAME  h.b.nel.family.
resource "porkbun_dns_record" "wildcard_h_b_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "*.h.b"
  type    = "CNAME"
  content = "h.b.nel.family"
}
# *.apps      CNAME  h.b.nel.family.
# The family cluster (k3s on romeo, modules/nixos/familyCluster): every
# tenant app is <app>-<tenant>.apps.nel.family, and famd is fam.apps. romeo's
# nginx terminates TLS with a wildcard cert and hands them to the cluster.
resource "porkbun_dns_record" "wildcard_apps_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "*.apps"
  type    = "CNAME"
  content = "h.b.nel.family"
}

# *.poseidon.b      CNAME  public.poseidon.b.nel.family.
resource "porkbun_dns_record" "wildcard_poseidon_b_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "*.poseidon.b"
  type    = "CNAME"
  content = "public.poseidon.b.nel.family"
}
# goose.h.b      CNAME  romeo.b.nel.family.
# Explicit name so it beats the *.h.b wildcard above, which would otherwise
# point it at the public ingress (66.118.47.137). romeo.b is romeo's tailnet
# address, and goose's nginx vhost only admits tailnet/LAN sources -- a roaming
# client egressing over its WAN was getting a 403. LAN clients never reach this
# record: romeo's unbound answers h.b.nel.family with 192.168.3.7 first.
resource "porkbun_dns_record" "goose_h_b_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "goose.h.b"
  type    = "CNAME"
  content = "romeo.b.nel.family"
}
# openclaw.h.b      CNAME  romeo.b.nel.family.
# Same reasoning as goose.h.b above: without an explicit name the *.h.b wildcard
# resolves openclaw to the public ingress, and openclaw's vhost only admits
# tailnet/LAN sources, so an off-LAN client gets a 403.
#
# This one also gates mobile pairing, not just the browser UI. The Android node
# scans a QR whose URL comes from plugins.entries.device-pair.config.publicUrl
# (https://openclaw.h.b.nel.family), so pairing away from home resolves through
# exactly this record.
#
# romeo.b is a 100.64/10 CGNAT address, so this only helps clients actually on
# the tailnet -- it does not make the service reachable from plain cellular.
resource "porkbun_dns_record" "openclaw_h_b_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "openclaw.h.b"
  type    = "CNAME"
  content = "romeo.b.nel.family"
}

# *.romeo.b      CNAME  romeo.b.nel.family.
resource "porkbun_dns_record" "wildcard_romeo_b_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "*.romeo.b"
  type    = "CNAME"
  content = "romeo.b.nel.family"
}
# romeo.kvm.nel.family      A
resource "porkbun_dns_record" "romeo_kvm_nel_family-A" {
  domain  = "nel.family"
  name    = "romeo.kvm"
  type    = "A"
  content = "100.67.188.61"
}
# romeo.kvm.nel.family      AAAA
resource "porkbun_dns_record" "romeo_kvm_nel_family-AAAA" {
  domain  = "nel.family"
  name    = "romeo.kvm"
  type    = "AAAA"
  content = "fd7a:115c:a1e0::7401:bc42"
}
# audiobooks      CNAME  audiobooks.h.b.nel.family.
resource "porkbun_dns_record" "audiobooks_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "audiobooks"
  type    = "CNAME"
  content = "audiobooks.h.b.nel.family"
}
# books      CNAME  romeo.b.nel.family.   (Calibre-Web-Automated on romeo)
# Points at romeo's tailnet address, not the public ingress: the vhost only
# admits tailnet/LAN sources, so resolving this to 66.118.47.137 would just
# hand roaming clients a 403. Same reasoning as goose.h.b / openclaw.h.b above.
#
# romeo.b is a 100.64/10 CGNAT address, so this only helps clients actually on
# the tailnet. An e-reader cannot join the tailnet, so the Kobo running KOReader
# syncs on the LAN only, where romeo's unbound answers books.nel.family with
# 192.168.3.7 before this record is ever consulted.
resource "porkbun_dns_record" "books_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "books"
  type    = "CNAME"
  content = "romeo.b.nel.family"
}
# auth      CNAME  h.b.nel.family.
resource "porkbun_dns_record" "auth_h_b_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "auth.h.b"
  type    = "CNAME"
  content = "h.b.nel.family"
}
# check      CNAME  esoteric-rattlesnake.pikapod.net.
resource "porkbun_dns_record" "check_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "check"
  type    = "CNAME"
  content = "esoteric-rattlesnake.pikapod.net"
}

resource "porkbun_dns_record" "monitor_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "monitor"
  type    = "CNAME"
  content = "gay-oxpecker.pikapod.net"
}

# The arr stack is tailnet-only (romeo's nginx refuses non-Tailscale sources),
# so these point at romeo's Tailscale address rather than the public h.b
# ingress. Tailnet clients then connect over Tailscale even on the home LAN.
resource "porkbun_dns_record" "wildcard_arr_b_nel_family" {
  domain  = "nel.family"
  name    = "*.arr.b"
  type    = "CNAME"
  content = "romeo.b.nel.family"
}

# The wildcard above does not match its own apex, and the arr dashboard lives at
# arr.b.nel.family itself.
resource "porkbun_dns_record" "arr_b_nel_family" {
  domain  = "nel.family"
  name    = "arr.b"
  type    = "CNAME"
  content = "romeo.b.nel.family"
}

# rss.b     CNAME  dainty-bull.pikapod.net
resource "porkbun_dns_record" "rss_b_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "rss.b"
  type    = "CNAME"
  content = "dainty-bull.pikapod.net"
}

# docs      CNAME  h.b.nel.family.
resource "porkbun_dns_record" "docs_h_b_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "docs.h.b"
  type    = "CNAME"
  content = "h.b.nel.family"
}
# health.b      CNAME  public.poseidon.b.nel.family.
resource "porkbun_dns_record" "health_b_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "health.b"
  type    = "CNAME"
  content = "public.whiskey.b.nel.family"
}
# key1._domainkey      CNAME  key1.nel.family._domainkey.migadu.com.
resource "porkbun_dns_record" "key1__domainkey_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "key1._domainkey"
  type    = "CNAME"
  content = "key1.nel.family._domainkey.migadu.com"
}
# key2._domainkey      CNAME  key2.nel.family._domainkey.migadu.com.
resource "porkbun_dns_record" "key2__domainkey_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "key2._domainkey"
  type    = "CNAME"
  content = "key2.nel.family._domainkey.migadu.com"
}
# key3._domainkey      CNAME  key3.nel.family._domainkey.migadu.com.
resource "porkbun_dns_record" "key3__domainkey_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "key3._domainkey"
  type    = "CNAME"
  content = "key3.nel.family._domainkey.migadu.com"
}
# media      CNAME  media.h.b.nel.family.
resource "porkbun_dns_record" "media_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "media"
  type    = "CNAME"
  content = "media.h.b.nel.family"
}

# PeerTube public instance on Romeo; LAN override lives in romeo/unbound.nix.
resource "porkbun_dns_record" "tube_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "tube"
  type    = "CNAME"
  content = "h.b.nel.family"
}

# social      CNAME  h.b.nel.family.   (GoToSocial public instance on romeo)
resource "porkbun_dns_record" "social_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "social"
  type    = "CNAME"
  content = "h.b.nel.family"
}

# bot      CNAME  h.b.nel.family.   (Matrix homeserver on romeo)
# server_name for the continuwuity instance in
# nixos/romeo/services/matrix.nix, and therefore the suffix on every MXID.
# Federation is enabled, so unlike the *.h.b names this has to be publicly
# reachable: remote homeservers resolve it, fetch
# https://bot.nel.family/.well-known/matrix/server, and are sent to
# bot.nel.family:443 -- which is why port 8448 is never opened. Same public
# ingress as social.nel.family above.
#
# LAN clients do not use this record: romeo's unbound RPZ answers
# bot.nel.family with 192.168.3.7 (see nixos/romeo/unbound.nix).
resource "porkbun_dns_record" "bot_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "bot"
  type    = "CNAME"
  content = "h.b.nel.family"
}

# nel.family apex -> ingress, so @user@nel.family webfinger/host-meta/nodeinfo
# resolve for GoToSocial split-domain federation (account-domain = nel.family,
# host = social.nel.family). Apex cannot be a CNAME; point at the ingress IP
# (same target as the h.b A record above).
resource "porkbun_dns_record" "nel_family-A" {
  domain  = "nel.family"
  type    = "A"
  content = "66.118.47.137"
  ttl     = 600
}

resource "porkbun_dns_record" "rom_nel_family" {
  domain  = "nel.family"
  name    = "rom"
  type    = "CNAME"
  content = "h.b.nel.family"
}

# gym      CNAME  h.b.nel.family.   (openGym on romeo)
# LAN clients do not use this record: romeo's unbound answers gym.nel.family
# with 192.168.3.7 (see nixos/romeo/unbound.nix). Passkeys are bound to this
# exact hostname, so it cannot change once anyone has enrolled one.
resource "porkbun_dns_record" "gym_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "gym"
  type    = "CNAME"
  content = "h.b.nel.family"
}

# nutrition CNAME h.b.nel.family.   (openNutrition on romeo; LAN answered by romeo's unbound)
# Passkeys people add to their account are bound to this exact hostname.
resource "porkbun_dns_record" "nutrition_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "nutrition"
  type    = "CNAME"
  content = "h.b.nel.family"
}

# tendant  CNAME  h.b.nel.family.   (tendant on romeo; LAN answered by romeo's unbound)
resource "porkbun_dns_record" "tendant_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "tendant"
  type    = "CNAME"
  content = "h.b.nel.family"
}

# prm      CNAME  h.b.nel.family.   (openPRM on romeo; LAN answered by romeo's unbound)
resource "porkbun_dns_record" "prm_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "prm"
  type    = "CNAME"
  content = "h.b.nel.family"
}

# silo     CNAME  h.b.nel.family.   (Silo media server on romeo; LAN answered by romeo's unbound)
resource "porkbun_dns_record" "silo_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "silo"
  type    = "CNAME"
  content = "h.b.nel.family"
}

# games    CNAME  h.b.nel.family.   (board games server on romeo; LAN answered by romeo's unbound)
resource "porkbun_dns_record" "games_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "games"
  type    = "CNAME"
  content = "h.b.nel.family"
}

# fray     CNAME  h.b.nel.family.   (Into the Fray on romeo; LAN answered by romeo's unbound)
resource "porkbun_dns_record" "fray_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "fray"
  type    = "CNAME"
  content = "h.b.nel.family"
}

# links    CNAME  h.b.nel.family.   (Linkwarden on romeo; LAN answered by romeo's unbound)
resource "porkbun_dns_record" "links_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "links"
  type    = "CNAME"
  content = "h.b.nel.family"
}

resource "porkbun_dns_record" "journal_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "journal"
  type    = "CNAME"
  content = "h.b.nel.family"
}

# recipes      CNAME  recipes.h.b.nel.family.
resource "porkbun_dns_record" "recipes_h_b_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "recipes"
  type    = "CNAME"
  content = "recipes.h.b.nel.family"
}
# vault      CNAME  public.poseidon.b.nel.family.
resource "porkbun_dns_record" "vault_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "vault"
  type    = "CNAME"
  content = "public.whiskey.b.nel.family"
}

resource "porkbun_dns_record" "grafana_b_nel_family-CNAME" {
  domain  = "nel.family"
  name    = "grafana.b"
  type    = "CNAME"
  content = "public.whiskey.b.nel.family"
}

resource "porkbun_dns_record" "nel_to-CAA" {
  domain  = "nel.to"
  type    = "CAA"
  content = "0 issue \"letsencrypt.org;validationmethods=dns-01\""
}

resource "porkbun_dns_record" "nel_to-CNAME" {
  domain  = "nel.to"
  type    = "CNAME"
  content = "h.b.nel.family"
}

resource "cloudflare_record" "bcnelson_dev-CAA" {
  zone_id         = "2afab945023de6634b53f500f6a537fe"
  name            = "bcnelson.dev"
  type            = "CAA"
  allow_overwrite = true
  data {
    flags = "0"
    tag   = "issue"
    value = "letsencrypt.org;validationmethods=dns-01"
  }
}

resource "cloudflare_record" "git_bcnelson_dev-CNAME" {
  zone_id         = "2afab945023de6634b53f500f6a537fe"
  name            = "git"
  type            = "CNAME"
  content         = "public.whiskey.b.nel.family"
  proxied         = false
  allow_overwrite = true
}

resource "porkbun_dns_record" "auth_nel_family-CNAME" {
  domain  = "nel.family"
  type    = "CNAME"
  name    = "auth"
  content = "public.whiskey.b.nel.family"
}

# ota.phone  CNAME  h.b.nel.family.   (graphene-nix OTA server on romeo)
#
# No LAN override is needed for this one, unlike the nel.family services above:
# romeo's unbound RPZ only covers the nel.family zone, but the hairpin rides the
# CNAME target instead. unbound has a "h.b.nel.family" redirect local-zone
# answering 192.168.3.7, and it consults that while chasing this CNAME, so LAN
# clients land on romeo directly and WAN clients go through the h.b ingress.
#
# Certificates for this name are issued on ROMEO over Cloudflare DNS-01
# (nixos/romeo/services/graphene-ota.nix), not on whiskey where git.bcnelson.dev
# lives. The zone CAA above pins dns-01, which is what that uses. Phones have
# this URL baked into their image, so it must outlive any move.
resource "cloudflare_record" "ota_phone_bcnelson_dev-CNAME" {
  zone_id         = "2afab945023de6634b53f500f6a537fe"
  name            = "ota.phone"
  type            = "CNAME"
  content         = "h.b.nel.family"
  proxied         = false
  allow_overwrite = true
}

# install.phone  CNAME  h.b.nel.family.   (oscar-os web installer on romeo)
#
# Same path as ota.phone above. Served by services.oscar-os.installer in
# nixos/romeo/services/graphene-ota.nix; it reads the releases from ota.phone
# cross-origin.
resource "cloudflare_record" "install_phone_bcnelson_dev-CNAME" {
  zone_id         = "2afab945023de6634b53f500f6a537fe"
  name            = "install.phone"
  type            = "CNAME"
  content         = "h.b.nel.family"
  proxied         = false
  allow_overwrite = true
}

# attest.phone  CNAME  h.b.nel.family.   (oscar-os attestation server on romeo)
#
# Same path as ota.phone above. Served by services.oscar-os.attestation in
# nixos/romeo/services/graphene-ota.nix. Phones pin this URL when the Auditor
# enrolls them, so like ota.phone it must outlive any move.
resource "cloudflare_record" "attest_phone_bcnelson_dev-CNAME" {
  zone_id         = "2afab945023de6634b53f500f6a537fe"
  name            = "attest.phone"
  type            = "CNAME"
  content         = "h.b.nel.family"
  proxied         = false
  allow_overwrite = true
}

resource "cloudflare_record" "bcnelson_dev-github-verify" {
  zone_id = "2afab945023de6634b53f500f6a537fe"
  name    = "_github-pages-challenge-bcnelson"
  type    = "TXT"
  content = "e8a64353bcac28974a44be20b4b899"
}

# bcnelson.page is the default git-pages domain: every *.bcnelson.page hostname
# is served by git-pages on whiskey, where the hostname label names a repo under
# git.bcnelson.dev/bcnelson (see nixos/whiskey/services/git-pages.nix).
# Certificates are a wildcard + apex pair issued over DNS-01, so pin the
# validation method the way the other zones do.
resource "porkbun_dns_record" "bcnelson_page-CAA" {
  domain  = "bcnelson.page"
  type    = "CAA"
  content = "0 issue \"letsencrypt.org;validationmethods=dns-01\""
}

# Wildcards match exactly one label, so this covers <repo>.bcnelson.page and
# deliberately nothing deeper.
#
# Address records, NOT a CNAME. A wildcard CNAME would also synthesize an answer
# for _acme-challenge.bcnelson.page, and both lego and Let's Encrypt follow
# CNAMEs on the challenge name (that is how ACME delegation works) -- so the
# DNS-01 challenge would be chased into the nel.family zone and the certificate
# would never issue. With address records, a TXT query at that name returns
# NODATA with no CNAME to follow, lego writes the real TXT, and per RFC 4592 an
# explicit record there stops wildcard synthesis for that name entirely. The
# same trap applies to any future underscore-prefixed record in this zone.
resource "porkbun_dns_record" "wildcard_bcnelson_page-A" {
  domain  = "bcnelson.page"
  name    = "*"
  type    = "A"
  content = "15.204.59.201"
}

resource "porkbun_dns_record" "wildcard_bcnelson_page-AAAA" {
  domain  = "bcnelson.page"
  name    = "*"
  type    = "AAAA"
  content = "2604:2dc0:202:300::b6a"
}

# homefirst.dev moves off Codeberg Pages onto git-pages on whiskey. It is a
# custom domain rather than part of the wildcard above, because the site lives
# at the apex and a [[wildcard]] pattern never matches its own apex. This TXT
# record is what authorizes publishing: git-pages reads it to learn which clone
# URL may publish here, then still asks Forgejo whether the publishing token has
# push permission on that repo. It authorizes the index site only, which is all
# an apex site needs.
resource "porkbun_dns_record" "homefirst_dev-forge-allowlist" {
  domain  = "homefirst.dev"
  name    = "_git-pages-forge-allowlist"
  type    = "TXT"
  content = "https://git.bcnelson.dev/home-first/homefirst.git"
}

# An apex cannot be a CNAME, so point it at whiskey's public addresses directly
# — the same pair public.whiskey.b.nel.family carries.
resource "porkbun_dns_record" "homefirst_dev-A" {
  domain  = "homefirst.dev"
  type    = "A"
  content = "15.204.59.201"
}

resource "porkbun_dns_record" "homefirst_dev-AAAA" {
  domain  = "homefirst.dev"
  type    = "AAAA"
  content = "2604:2dc0:202:300::b6a"
}

# git-pages keys sites on the Host header, so www is a separate site rather than
# an alias for the apex; nginx on whiskey redirects it.
resource "porkbun_dns_record" "www_homefirst_dev-CNAME" {
  domain  = "homefirst.dev"
  name    = "www"
  type    = "CNAME"
  content = "public.whiskey.b.nel.family"
}

resource "porkbun_dns_record" "homefirst_dev-CAA" {
  domain  = "homefirst.dev"
  type    = "CAA"
  content = "0 issue \"letsencrypt.org;validationmethods=dns-01\""
}

resource "porkbun_dns_record" "nel_family-github-verify" {
  domain  = "nel.family"
  type    = "TXT"
  name    = "_github-pages-challenge-bcnelson"
  content = "fd1501e619123965c3b215277162ad"
}
