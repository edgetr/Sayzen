import { lazy, useState, type ComponentType } from "react";

type Module = { default: ComponentType };

/** A code-split page that can be fetched ahead of time. Once fetched it renders at once, without suspending. */
export type Preloadable = ComponentType & { preload: () => Promise<unknown> };

export function preloadable(load: () => Promise<Module>): Preloadable {
  let loaded: ComponentType | undefined;
  let pending: Promise<Module> | undefined;
  const preload = () => (pending ??= load().then(module => { loaded = module.default; return module; }, error => { pending = undefined; throw error; }));
  const Lazy = lazy(preload);
  function Page() {
    // Chosen once per mount, so a page that suspended on its first visit is not swapped (and remounted) when it arrives.
    const [Loaded] = useState(() => loaded);
    return Loaded ? <Loaded /> : <Lazy />;
  }
  return Object.assign(Page, { preload });
}

/** Runs `work` when the page is idle. WebKit has no requestIdleCallback, so it falls back to a short timeout. */
export function whenIdle(work: () => void, timeout = 1500): () => void {
  if (typeof window.requestIdleCallback === "function") {
    const id = window.requestIdleCallback(() => work(), { timeout });
    return () => window.cancelIdleCallback(id);
  }
  const id = window.setTimeout(work, 200);
  return () => window.clearTimeout(id);
}

/** Fetches every page in the background, one after another, so later navigation never waits for code. */
export function preloadAll(pages: Iterable<Preloadable>) {
  return whenIdle(() => {
    void [...pages].reduce<Promise<unknown>>((previous, page) => previous.then(() => page.preload()).catch(() => {}), Promise.resolve());
  });
}
