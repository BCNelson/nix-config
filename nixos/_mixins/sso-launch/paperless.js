// django-allauth answers a GET here with a "Continue?" form, and starts the
// sign-in when it is posted with its CSRF token.
const path = "/accounts/oidc/authentik/login/";
const page = await fetch(path);
if (!page.ok) throw new Error(`${path}: HTTP ${page.status}`);
const token = new DOMParser()
  .parseFromString(await page.text(), "text/html")
  .querySelector("input[name=csrfmiddlewaretoken]");
if (!token) throw new Error("no CSRF token on the sign-in page");
post(path, { csrfmiddlewaretoken: token.value });
