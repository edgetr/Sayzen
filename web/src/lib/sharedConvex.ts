// The part of shared notes that needs Convex's client (shared.tsx): its own chunk, fetched only when someone is signed
// in to the optional account.
import { ConvexReactClient } from "convex/react";
import { makeFunctionReference } from "convex/server";
import { RelaySocket } from "./relaySocket";
import { sharedFailure, type SharedBackend } from "./shared";

/** A client for the shared notes' server whose socket is the engine's relay. */
export function createClient(url: string) {
  return new ConvexReactClient(url, { webSocketConstructor: RelaySocket as unknown as typeof WebSocket, unsavedChangesWarning: false });
}

export function convexBackend(client: ConvexReactClient): SharedBackend {
  return {
    convex: client,
    watch(path, args, update) {
      const watch = client.watchQuery(makeFunctionReference<"query">(path), args);
      const read = () => {
        try { update(watch.localQueryResult()); } catch (error) { update(undefined, sharedFailure(error)); }
      };
      read();
      return watch.onUpdate(read);
    },
    query: (path, args) => client.query(makeFunctionReference<"query">(path), args),
    mutation: (path, args) => client.mutation(makeFunctionReference<"mutation">(path), args),
  };
}
