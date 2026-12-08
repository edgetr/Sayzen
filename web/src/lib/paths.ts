/** A folder's own name from its path, on either system: "/Users/a/site" and "C:\Users\a\site" are both "site". */
export const folderName = (path?: string) => (path ? path.split(/[\\/]/).filter(Boolean).pop() ?? path : "");
/** A path under the Mac's home folder as people write it: "/Users/a/Library/x" is "~/Library/x". Other paths stay. */
export const homePath = (path: string) => path.replace(/^\/Users\/[^/]+(?=\/|$)/, "~");
