# Family cluster tenants, shared by romeo (the cluster: namespaces, quotas,
# famd) and whiskey (Forgejo: one organization per tenant, whose members
# are its owners, and one Authorized Integration per member so famd can
# mint their git credentials). Tenant names are Forgejo organization names
# and can't contain dashes (they're also DNS labels: <app>-<tenant>.apps...).
#
# members are Authentik usernames, which are also their Forgejo usernames.
{
  bclab = {
    members = ["bcnelson"];
    description = "Bradley's experiments";
  };
  aaron = {
    members = ["parkeraaronc"];
    description = "Aaron's apps";
  };
}
