import { useEffect, useRef } from "react";

/** A keyboard action can turn into Cancel while waiting, then into a new action.
 *  Follow those replacements only while focus hasn't moved elsewhere. */
export function useActionFocus(pending: boolean) {
  const action = useRef<HTMLButtonElement>(null);
  const follow = useRef(false);
  const remember = () => { follow.current = document.activeElement === action.current; };
  useEffect(() => {
    const button = action.current;
    if (!follow.current || !button || button.disabled) return;
    if (document.activeElement === document.body) button.focus();
    follow.current = pending && document.activeElement === button;
  });
  return { action, remember };
}
