// NextAuth only starts a sign-in from a POST carrying its CSRF token.
const { csrfToken } = await json("/api/v1/auth/csrf");
post("/api/v1/auth/signin/authentik", {
  csrfToken,
  callbackUrl: `${location.origin}/`,
});
