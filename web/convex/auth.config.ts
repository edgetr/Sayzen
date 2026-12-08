import type { AuthConfig } from "convex/server";

// Convex sets the deployment's environment on `process.env`; Node's own types aren't installed here.
declare const process: { env: Record<string, string | undefined> };

// Sayzen signs in with Clerk as an OpenID Connect provider (native, PKCE, a loopback redirect) and Convex accepts that
// sign-in's id_token: its `iss` is the Clerk Frontend API URL and its `aud` the OAuth client's id. Both come from the
// deployment's environment (`npx convex env set`), so moving to Clerk's production instance changes only these two
// values (docs/agents/accounts.md, "Going to production").
export default {
  providers: [
    {
      domain: process.env.CLERK_FRONTEND_API_URL!,
      applicationID: process.env.CLERK_OAUTH_CLIENT_ID!,
    },
  ],
} satisfies AuthConfig;
