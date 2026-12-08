import { mutation, query } from "./_generated/server";
import { currentUser, ensureUser, person } from "./access";

/** Records the person signed in (from their sign-in's claims) and says who they are here. The page calls it once it
 *  connects, before anything else. */
export const ensure = mutation({
  args: {},
  handler: async ctx => person(await ensureUser(ctx)),
});

export const me = query({
  args: {},
  handler: async ctx => {
    const user = await currentUser(ctx);
    return user ? person(user) : null;
  },
});
