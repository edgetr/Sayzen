// How the palette matches what was typed and how much of each kind it shows.

/** The most results of each kind: a handful, so the whole answer fits without hunting through it. */
export const limits = { screens: 6, settings: 5, actions: 3, notes: 5, history: 5, recentNotes: 4 } as const;

const fold = (value: string) => value.toLocaleLowerCase().normalize("NFD").replace(/\p{Diacritic}/gu, "");

/** Whether every word typed appears somewhere in `text`, whatever the case or accents (Besiktas finds Beşiktaş). */
export function matches(query: string, text: string) {
  const hay = fold(text);
  return fold(query).split(/\s+/).filter(Boolean).every(word => hay.includes(word));
}

/** The items that match, best first: a name that starts with what was typed, then one with a word that does, then
 *  the rest, each in the order they came. `name` is what the row shows; `words` may add more to match on. */
export function rank<T>(query: string, items: readonly T[], words: (item: T) => string, name: (item: T) => string = words): T[] {
  const typed = fold(query.trim());
  const score = (item: T) => {
    const label = fold(name(item));
    return label.startsWith(typed) ? 0 : label.split(/\s+/).some(word => word.startsWith(typed)) ? 1 : 2;
  };
  return items.filter(item => matches(query, words(item)))
    .map((item, index) => ({ item, index, score: score(item) }))
    .sort((a, b) => a.score - b.score || a.index - b.index)
    .map(entry => entry.item);
}
