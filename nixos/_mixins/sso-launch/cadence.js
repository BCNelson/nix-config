// Cadence signs in entirely in the browser with oidc-client-ts, which has no
// start URL. So write the pending sign-in where that library looks for it
// (localStorage "oidc.<state>", its SigninState.toStorageString) and let
// Cadence's /callback finish. If the library ever changes that format,
// Cadence shows "Sign-in failed" with a working "Try again" button.
const { oidc } = await json("/api/v3/auth/config");
const user = JSON.parse(
  localStorage.getItem(`oidc.user:${oidc.issuer}:${oidc.client_id}`) ?? "null",
);
if (user?.expires_at > Date.now() / 1000 + 60) return go("/");

const { authorization_endpoint } = await json(
  `${oidc.issuer.replace(/\/$/, "")}/.well-known/openid-configuration`,
);
const random = () => crypto.randomUUID().replaceAll("-", "");
const id = random();
const code_verifier = random() + random() + random();
const digest = await crypto.subtle.digest(
  "SHA-256",
  new TextEncoder().encode(code_verifier),
);
const code_challenge = btoa(String.fromCharCode(...new Uint8Array(digest)))
  .replaceAll("+", "-")
  .replaceAll("/", "_")
  .replaceAll("=", "");
const redirect_uri = `${location.origin}/callback`;
const scope = "openid profile email";
localStorage.setItem(
  `oidc.${id}`,
  JSON.stringify({
    id,
    created: Math.floor(Date.now() / 1000),
    request_type: "si:r",
    code_verifier,
    authority: oidc.issuer,
    client_id: oidc.client_id,
    redirect_uri,
    scope,
    extraTokenParams: {},
  }),
);
const url = new URL(authorization_endpoint);
url.search = new URLSearchParams({
  client_id: oidc.client_id,
  redirect_uri,
  response_type: "code",
  scope,
  state: id,
  code_challenge,
  code_challenge_method: "S256",
  ...(oidc.audience && oidc.audience !== oidc.client_id
    ? { audience: oidc.audience }
    : {}),
});
go(url);
