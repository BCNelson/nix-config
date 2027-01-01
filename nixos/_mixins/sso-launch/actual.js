// Actual starts OpenID with a POST that answers with the authorize URL; what
// its own "Sign in with OpenID" button does (Login.tsx).
const { data } = await json("/account/login", {
  method: "POST",
  headers: { "Content-Type": "application/json" },
  body: JSON.stringify({ loginMethod: "openid", returnUrl: location.origin }),
});
go(data.returnUrl);
