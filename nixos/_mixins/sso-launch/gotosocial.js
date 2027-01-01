// GoToSocial's only signed-in page is its settings panel, an OAuth client of
// the instance that keeps its state with redux-persist. Do what its login
// form does (authorizeFlow in web/source/settings/lib/query/login):
// register the app, store it as "awaitingcallback", and go authorize.
// GoToSocial then asks once to allow the panel; the token is kept, so later
// launches open the panel directly.
const KEY = "persist:gotosocial-settings";
const settings = `${location.origin}/settings`;
const saved = JSON.parse(localStorage.getItem(KEY) ?? "{}");
const login = JSON.parse(saved.login ?? "{}");
if (login.current === "loggedin" && login.token) {
  const check = await fetch("/api/v1/accounts/verify_credentials", {
    headers: { Authorization: login.token },
  });
  // Anything but a refused token is for the panel itself to report.
  if (check.status !== 401) return go(settings);
}
const app = await json("/api/v1/apps", {
  method: "POST",
  headers: { "Content-Type": "application/json" },
  body: JSON.stringify({
    client_name: "GoToSocial Settings",
    scopes: "read write admin",
    redirect_uris: settings,
    website: settings,
  }),
});
localStorage.setItem(
  KEY,
  JSON.stringify({
    login: JSON.stringify({
      instanceUrl: location.origin,
      app: { client_id: app.client_id, client_secret: app.client_secret },
      current: "awaitingcallback",
      expectingRedirect: true,
    }),
    _persist: JSON.stringify({ version: -1, rehydrated: true }),
  }),
);
const url = new URL("/oauth/authorize", location.origin);
url.search = new URLSearchParams({
  client_id: app.client_id,
  redirect_uri: settings,
  response_type: "code",
  // "+"-separated, as the panel sends it.
  scope: app.scopes.join("+"),
});
go(url);
