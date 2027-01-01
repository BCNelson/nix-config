// qui hands out a fresh authorize URL (and sets the matching state in its
// session cookie) from its config endpoint; its login button goes there.
const { authorizationUrl } = await json("/api/auth/oidc/config");
if (!authorizationUrl) throw new Error("qui can't reach authentik");
go(authorizationUrl);
