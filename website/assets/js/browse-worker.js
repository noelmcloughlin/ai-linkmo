// The data page's engine. It runs SQLite's own WebAssembly build in a worker
// of its own, so a slow statement never freezes the page, and the page can
// stop one by ending the worker. The database is fetched from the site, held
// in memory and opened for reading alone.
//
// The page sends { id, open: { url, size, engine, wasm } } once, then
// { id, sql, bind, limit } for each statement. Each gets one answer under its
// id: what loadDatabase() or run() returns, or { error }. While the database
// downloads, { progress } says how far it has come, from 0 to 1.
let db;

// SQLite's module and its binary are the site's own, in vendor/ beside this
// worker. The page names only their release, `engine` and `wasm`, each the
// part of the file's hash that ends its address, so a browser never pairs one
// release's module with another's binary. The worker loads no script from an
// address a message gives.
const vendor = (file, release) => new URL(`vendor/${file}?v=${encodeURIComponent(release)}`, import.meta.url).href;

// The database's bytes. `size` is the file's size as the build measured it:
// a server that compresses the file gives its length header another figure.
// A file that has grown since the page was built gets the room it needs.
async function download(url, size) {
  const answer = await fetch(url);
  if (!answer.ok) throw new Error(`${answer.status} ${answer.statusText}`.trim());
  let bytes = new Uint8Array(size);
  let got = 0;
  const reader = answer.body.getReader();
  for (let part = await reader.read(); !part.done; part = await reader.read()) {
    if (got + part.value.byteLength > bytes.byteLength) {
      const wider = new Uint8Array(Math.max(bytes.byteLength * 2, got + part.value.byteLength));
      wider.set(bytes.subarray(0, got));
      bytes = wider;
    }
    bytes.set(part.value, got);
    got += part.value.byteLength;
    postMessage({ progress: got / Math.max(got, size) });
  }
  return bytes.subarray(0, got);
}

// Not named open(): CodeQL reads a call to that as the browser's window.open().
async function loadDatabase({ url, size, engine, wasm }) {
  const [{ default: start }, bytes] = await Promise.all([import(vendor("sqlite3.js", engine)), download(url, size)]);
  const sqlite3 = await start({ locateFile: () => vendor("sqlite3.wasm", wasm) });
  // A statement that fails is answered to the page, which says so. SQLite's own note of it in the console is left out.
  sqlite3.config.warn = () => {};
  // A database last written in WAL mode says so in bytes 18 and 19 of its
  // header, and SQLite then wants the log beside it, which a database in
  // memory cannot have. The build serves no database whose log holds a
  // write, so the file is whole, and the two bytes are set to the plain mode,
  // as SQLite's own importer sets them.
  if (bytes[18] === 2 || bytes[19] === 2) bytes.set([1, 1], 18);
  // The bytes are copied into SQLite's own memory, which the database then
  // owns and frees. A write to it is refused.
  db = new sqlite3.oo1.DB();
  const { SQLITE_DESERIALIZE_FREEONCLOSE: owned, SQLITE_DESERIALIZE_READONLY: readonly } = sqlite3.capi;
  db.checkRc(sqlite3.capi.sqlite3_deserialize(db.pointer, "main", sqlite3.wasm.allocFromTypedArray(bytes), bytes.byteLength, bytes.byteLength, owned | readonly));
  // A file that is no database is found out here, not at the reader's first statement.
  db.selectValue("select count(*) from sqlite_master");
  return { version: sqlite3.version.libVersion };
}

// The rows of the first statement that gives any, up to `limit` of them, and
// whether it had more. A blob is sent as its size, since its bytes are no text.
function run({ sql, bind, limit }) {
  const columns = [];
  const rows = [];
  let more = false;
  db.exec({
    sql,
    bind,
    rowMode: "array",
    columnNames: columns,
    callback(row) {
      // The row past the limit says there are more, and ends the statement.
      if (rows.length === limit) {
        more = true;
        return false;
      }
      rows.push(row.map((value) => (value instanceof Uint8Array ? { bytes: value.byteLength } : value)));
    },
  });
  return { columns, rows, more };
}

addEventListener("message", async ({ data: { id, open: file, ...statement } }) => {
  try {
    postMessage({ id, ...(file ? await loadDatabase(file) : run(statement)) });
  } catch (error) {
    // SQLite's own words, without the code they come with.
    postMessage({ id, error: String(error?.message ?? error).replace(/^SQLITE_\w+: sqlite3 result code \d+: /, "") });
  }
});
