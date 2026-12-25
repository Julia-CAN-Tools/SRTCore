// One append-only journal per browser recording. Store chunks, never tokens.
// Download is still available if private browsing disables IndexedDB.
export function journal() {
  return new Promise<IDBDatabase>((resolve, reject) => {
    const req = indexedDB.open("srt-studio-recordings", 1);
    req.onupgradeneeded = () => req.result.createObjectStore("chunks");
    req.onerror = () => reject(req.error);
    req.onsuccess = () => resolve(req.result);
  });
}
const range = (id: string) =>
  IDBKeyRange.bound([id, 0], [id, Number.MAX_SAFE_INTEGER]);
export function write(
  db: IDBDatabase,
  id: string,
  first: number,
  chunks: string[],
  fail: () => void,
) {
  const tx = db.transaction("chunks", "readwrite");
  tx.onabort = fail;
  chunks.forEach((s, i) => tx.objectStore("chunks").add(s, [id, first + i]));
}
export function clear(db: IDBDatabase, id: string) {
  db.transaction("chunks", "readwrite").objectStore("chunks").delete(range(id));
}
export function pending(db: IDBDatabase, ready: (ids: string[]) => void) {
  const req = db.transaction("chunks").objectStore("chunks").getAllKeys();
  req.onsuccess = () =>
    ready([...new Set(req.result.map((k) => (k as string[])[0]))]);
}
export function recover(
  db: IDBDatabase,
  id: string,
  ready: (s: string) => void,
) {
  const req = db.transaction("chunks").objectStore("chunks").getAll(range(id));
  req.onsuccess = () => ready(req.result.join(""));
}
