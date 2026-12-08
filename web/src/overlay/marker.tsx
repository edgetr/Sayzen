// The island minimised while agents work: the agents' icons left of the notch, the plan step and the usage right of
// it, and the elapsed time on a slim row under the notch. A second agent's icon glides out from under the notch;
// the step and the usage roll like an odometer as they count up.
import { useLayoutEffect, useRef, type ReactNode } from "react";
import { AgentIcon, Elapsed, Progress, Roll } from "./components";
import { reducedMotion } from "./stream";

/** Each wing is this wide beside the notch; the icons sit at these offsets in the left one. */
const WING = 133;
const PLACES = [14, 26];

export type MarkerAgent = { key: string; iconUrl?: string; label: string };

const cup = (
  <svg className="sz-cup" viewBox="0 0 16 16" aria-hidden="true">
    <path d="M3 6.5h8v3.2a3.3 3.3 0 0 1-3.3 3.3H6.3A3.3 3.3 0 0 1 3 9.7z" /><path d="M11 7.5h1a1.6 1.6 0 0 1 0 3.2h-1.2" />
    <path className="steam" d="M5.5 2.5c-.6.8.6 1.4 0 2.2M8.5 2.5c-.6.8.6 1.4 0 2.2" />
  </svg>
);

/** `awake` (its words, for the tooltip) shows a cup beside the time while Sayzen keeps the Mac awake. */
export function AgentMarker({ agents, progress, usage, since, notchWidth, title, awake }: {
  agents: MarkerAgent[]; progress?: { current: number; total: number } | null; usage?: ReactNode; since?: number; notchWidth: number; title: string; awake?: string;
}) {
  const wing = useRef<HTMLDivElement>(null);
  const shown = useRef<Set<string> | null>(null);
  // An agent that joins glides out from under the notch to its place beside the first (600 ms, on --spring).
  useLayoutEffect(() => {
    const before = shown.current;
    shown.current = new Set(agents.map(agent => agent.key));
    if (!before || reducedMotion()) return;
    wing.current?.querySelectorAll<HTMLElement>(".sz-agent").forEach((icon, index) => {
      if (before.has(icon.dataset.agent ?? "")) return;
      icon.animate([{ translate: `${WING + 2}px 0` }, { translate: `${PLACES[index]}px 0` }], { duration: 600, easing: "cubic-bezier(0.22, 1, 0.36, 1)" });
    });
  });
  return (
    <div className="sz-compact" style={{ width: Math.max(notchWidth, 160) + 2 * WING }} title={title}>
      <div className="sz-wing left" ref={wing}>
        {agents.slice(0, PLACES.length).map((agent, index) => (
          <span key={agent.key} className="sz-agent" data-agent={agent.key} style={{ translate: `${PLACES[index]}px 0` }}>
            <AgentIcon src={agent.iconUrl} label={agent.label} />
          </span>
        ))}
      </div>
      <div className="sz-wing right">
        {progress && <Progress current={progress.current} total={progress.total} />}
        {usage}
      </div>
      <div className="sz-compact-foot">{awake && <span className="sz-awake" title={awake} aria-label={awake}>{cup}</span>}<Elapsed since={since} /></div>
    </div>
  );
}

const MARK = "";
/** A usage line whose number rolls, its words around it as the language puts them ("5h 38%", "5s %38"). */
export function Usage({ text, value }: { text: (value: string) => string; value: string }) {
  const [before, after = ""] = text(MARK).split(MARK);
  return <span className="sz-usage">{before}<Roll value={value} />{after}</span>;
}
