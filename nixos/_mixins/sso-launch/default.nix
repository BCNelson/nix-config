# Launcher pages for authentik's application tiles.
#
# OIDC has no usable "IdP-initiated" login: the app has to start the flow
# itself, so a tile only lands signed in if its meta_launch_url is a URL that
# starts it. Most apps have one (e.g. Grafana's /login/generic_oauth) and the
# blueprint points straight at it. These apps only start a sign-in from their
# login page's JavaScript, so nginx serves a tiny page on the app's own origin
# that makes the same calls and leaves for authentik. People who go to the app
# directly, and break-glass password logins, still see its normal login page.
#
# Usage:
#   locations."= /authentik-login" =
#     import ../../_mixins/sso-launch { inherit pkgs; } "linkwarden";
#
# `name` picks ./<name>.js, run as an async function body with these helpers:
#   json(url, init)    fetch, throw unless 2xx, parse
#   go(url)            leave, without keeping this page in the history
#   post(url, fields)  leave by submitting a form
# If it throws, the page says so and links to the app.
{ pkgs }:
name:
let
  page = pkgs.writeText "sso-launch-${name}.html" ''
    <!doctype html>
    <html lang="en">
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>Signing in…</title>
    <style>
      :root { color-scheme: light dark; }
      body { font: 1rem system-ui, sans-serif; text-align: center; margin-top: 30vh; }
    </style>
    <p id="status">Signing in…</p>
    <noscript><a href="/">Continue to the app</a></noscript>
    <script>
      const json = async (url, init) => {
        const res = await fetch(url, init);
        if (!res.ok) throw new Error(url + ": HTTP " + res.status);
        return res.json();
      };
      const go = (url) => location.replace(url);
      const post = (action, fields) => {
        const form = document.createElement("form");
        form.method = "post";
        form.action = action;
        for (const [name, value] of Object.entries(fields)) {
          const input = document.createElement("input");
          input.type = "hidden";
          input.name = name;
          input.value = value;
          form.append(input);
        }
        document.body.append(form);
        form.submit();
      };
      (async () => {
    ${builtins.readFile (./. + "/${name}.js")}
      })().catch((err) => {
        console.error(err);
        const link = document.createElement("a");
        link.href = "/";
        link.textContent = "Continue to the app";
        document.getElementById("status").replaceChildren(
          "Automatic sign-in didn't work. ", link);
      });
    </script>
    </html>
  '';
in
{
  alias = "${page}";
  extraConfig = ''
    default_type text/html;
    charset utf-8;
    add_header Cache-Control "no-store";
    add_header X-Frame-Options "DENY";
    add_header Content-Security-Policy "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self' https://auth.nel.family; form-action 'self' https://auth.nel.family; base-uri 'none'; frame-ancestors 'none'";
  '';
}
