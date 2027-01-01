// The start URL names the OIDC plugin's installation, a number that changes
// if the plugin is reinstalled, so look it up.
const { items } = await json("/api/v2/auth/providers");
const sso = items.find((p) => p.mode === "oauth");
if (!sso) throw new Error("Silo offers no single sign-on");
go(`/api/v2/auth/oauth/${sso.installation_id}/start?next=/`);
