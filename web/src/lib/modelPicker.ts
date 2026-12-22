// What a model picker lists: the newest model of each family, then the older ones behind "See more".

export type ModelChoice = { value: string; label: string; model_id: string };
/** Swift: ModelCatalog.object(selected:), plus the name of an OpenRouter model picked through the search. */
export type Catalog = { featured: ModelChoice[]; legacy: ModelChoice[]; allows_custom: boolean; selected: string; selected_label?: string | null; fetched_at: number | null };
type Option = { value: string; label: string };

/** The chosen model is always among `shown`, under the newest ones, even once it is an older model or one the list no
 *  longer has: an exact choice never moves by itself. The catalog names only its own selection, so another role's
 *  model that isn't in the list shows as its id. */
export function modelGroups(catalog: Catalog | undefined, selected: string): { shown: Option[]; older: Option[] } {
  if (!catalog) return { shown: [], older: [] };
  const option = ({ value, label }: ModelChoice): Option => ({ value, label });
  const shown = catalog.featured.map(option);
  if (selected && !shown.some(item => item.value === selected)) {
    const older = catalog.legacy.find(item => item.value === selected);
    shown.push(older ? option(older) : { value: selected, label: (selected === catalog.selected && catalog.selected_label) || selected });
  }
  return { shown, older: catalog.legacy.filter(item => item.value !== selected).map(option) };
}
