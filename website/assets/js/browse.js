// A database's page. SQLite's own WebAssembly build holds the database in a
// worker, and this script asks it for rows and draws them: the tables, a
// table's rows with a search, filters and a count of each value of a column,
// one row with the rows that point at it, and a box for the reader's own
// SQL. Each view has an address under the page's, so a link opens it again:
//
//   #/                     the tables
//   #/<table>?<options>    a table's rows
//   #/<table>/<key>        one row, by its primary key
//   #/?sql=<statement>     the SQL box, filled in and not yet run
//
// A table's options are Datasette's: _search, _sort, _sort_desc, _page,
// _facet, and a filter as <column>=<value> or <column>__<how>=<value>. From
// an address, only the name of a table or a column the database holds
// reaches a statement, quoted, and every value is bound. What the database
// holds is written to the page as text, never as HTML.

const OPTIONS = ["_search", "_sort", "_sort_desc", "_page", "_facet"];
// The rows on one page of a table, the most shown of the reader's own
// statement, and the most written to a file.
const PAGE = 100;
const SHOWN = 1000;
const SAVED = 100000;
// The most values listed when a column's values are counted.
const COUNTED = 30;
// The characters of a value a table shows. The row's own page shows them all.
const LONG = 300;

const numeral = new Intl.NumberFormat("en");
const count = (n, noun) => `${numeral.format(n)} ${noun}${n === 1 ? "" : "s"}`;
const quote = (name) => `"${String(name).replaceAll('"', '""')}"`;
// A value as SQL, for the statement a reader may edit.
const literal = (value) => (typeof value === "string" ? `'${value.replaceAll("'", "''")}'` : String(value));
// A statement's values, bound by number: put() takes one and gives its place.
const binder = (bind = []) => ({ bind, put: (value) => `?${bind.push(value)}` });

// A view's address under the page's: its path, each part encoded, then its options.
function address(parts, options = []) {
  const query = new URLSearchParams(options).toString();
  return `#/${parts.map(encodeURIComponent).join("/")}${query && `?${query}`}`;
}

// The view an address names. One that is no view's, such as #main, gives nothing.
function route(hash) {
  if (hash.length > 1 && !hash.startsWith("#/")) return null;
  const [path, ...query] = hash.slice(2).split("?");
  try {
    return { parts: path ? path.split("/").map(decodeURIComponent) : [], options: new URLSearchParams(query.join("?")) };
  } catch {
    return { parts: [], options: new URLSearchParams() };
  }
}

// The number a piece of text spells, when it is the one way to write that
// number. An address holds every value as text, and a column with no
// declared type may hold the number, which SQLite never finds equal to text.
const spelled = (text) => (/^-?\d/.test(text) && String(Number(text)) === text ? Number(text) : undefined);
const same = (column, put, text) => (spelled(text) === undefined ? `${column} = ${put(text)}` : `(${column} = ${put(text)} or ${column} = ${put(spelled(text))})`);
const compared = (sign) => (column, put, text) => `${column} ${sign} ${put(spelled(text) ?? text)}`;
// Text as a LIKE pattern that finds it anywhere. Its own % and _ stand for themselves.
const within = (text) => `%${text.replace(/[\\%_]/g, "\\$&")}%`;

// The ways a filter tests a column, by the ending an address gives the
// column's name, as Datasette has them: the words for the page, and the SQL
// for a quoted column.
const HOW = {
  exact: ["is", same],
  not: ["is not", (column, put, text) => `not ${same(column, put, text)}`],
  contains: ["contains", (column, put, text) => `${column} like ${put(within(text))} escape '\\'`],
  startswith: ["starts with", (column, put, text) => `${column} like ${put(within(text).slice(1))} escape '\\'`],
  gt: ["is more than", compared(">")],
  gte: ["is at least", compared(">=")],
  lt: ["is less than", compared("<")],
  lte: ["is at most", compared("<=")],
  isnull: ["is null", (column) => `${column} is null`],
  notnull: ["is not null", (column) => `${column} is not null`],
};
const valueless = (how) => how === "isnull" || how === "notnull";
// The name an address gives a filter on a column.
const filterKey = (column, how = "exact") => (how === "exact" && !OPTIONS.includes(column) ? column : `${column}__${how}`);

// What an address asks of a table's rows. A column the table lacks is left
// out, and so is a way to test one that is not in the list above.
function reading(table, options) {
  const named = (name) => table.columns.find((column) => column.name === name)?.name;
  const filters = [];
  for (const [key, value] of options) {
    const cut = key.lastIndexOf("__");
    if (OPTIONS.includes(key)) continue;
    if (named(key)) filters.push({ key, column: key, how: "exact", value });
    else if (named(key.slice(0, Math.max(cut, 0))) && Object.hasOwn(HOW, key.slice(cut + 2))) filters.push({ key, column: key.slice(0, cut), how: key.slice(cut + 2), value });
  }
  const down = named(options.get("_sort_desc"));
  const asked = down ?? named(options.get("_sort"));
  const declared = Array.isArray(table.about.facets) ? table.about.facets : [];
  const added = [...new Set(options.getAll("_facet"))].filter((name) => named(name) && !declared.includes(name));
  const page = Math.floor(Number(options.get("_page")));
  return {
    filters,
    search: (options.get("_search") ?? "").trim(),
    // The order the address asks for, else the one the metadata sets.
    asked,
    sort: asked ?? named(table.about.sort_desc) ?? named(table.about.sort),
    descending: asked ? Boolean(down) : Boolean(named(table.about.sort_desc)),
    // A page that is no whole number from 1 is the first.
    page: page >= 1 && page <= 1e7 ? page : 1,
    // The columns whose values are counted: the metadata's, then the reader's.
    added,
    facets: [...declared.filter(named), ...added],
  };
}

// The rows a search finds. A table with a full-text index is asked for each
// word and each word's beginning. Any other is asked for the rows that hold
// the words in a column, and so is an indexed one when `plain` is set.
function found(table, words, put, plain) {
  if (table.search && !plain) {
    const match = put(words.split(/\s+/).map((word) => `"${word.replaceAll('"', '""')}"`).map((word) => `(${word} OR ${word} *)`).join(" AND "));
    const index = quote(table.search.index);
    return table.search.on ? `${table.search.on} in (select rowid from ${index} where ${index} match ${match})` : `${index} match ${match}`;
  }
  const pattern = put(within(words));
  return `(${table.columns.map((column) => `${quote(column.name)} like ${pattern} escape '\\'`).join(" or ")})`;
}

// The parts of a statement over a table's rows: which, and in what order.
// The table's key ends the order, so the rows of two pages never overlap.
function where(table, { filters, search, plain }, put) {
  const tests = filters.map(({ column, how, value }) => HOW[how][1](quote(column), put, value));
  if (search) tests.push(found(table, search, put, plain));
  return tests.length ? ` where ${tests.join(" and ")}` : "";
}
function order(table, { sort, descending }) {
  const by = [...(sort ? [`${quote(sort)}${descending ? " desc" : ""}`] : []), ...table.key.map((part) => part.sql)];
  return by.length ? ` order by ${by.join(", ")}` : "";
}

// What a full-text index says of itself in the statement that made it: the
// table it covers, and the column of that table its row numbers are. Nothing
// for a virtual table of another kind.
function indexed(sql) {
  if (!/\busing\s+fts5\s*\(/i.test(sql)) return null;
  const option = (name) => new RegExp(`\\b${name}\\s*=\\s*(?:"([^"]*)"|'([^']*)'|\\[([^\\]]*)\\]|\`([^\`]*)\`|([^\\s,)]+))`, "i").exec(sql)?.slice(1).find((value) => value !== undefined);
  return { content: option("content"), rowid: option("content_rowid") };
}

// The column that names a table's rows: the one the metadata gives, else, as
// Datasette finds it, a column called name or title, or the other column of a
// table of two whose first is id or pk.
function labelled(names, given) {
  if (names.includes(given)) return given;
  const keys = names.filter((name) => name === "id" || name === "pk");
  return names.find((name) => ["name", "title"].includes(name.toLowerCase())) ?? (names.length === 2 && keys.length === 1 ? names.find((name) => name !== keys[0]) : undefined);
}

// Rows as CSV. A value with a comma, a quote or a line break is quoted, and a
// null or a blob is empty.
function csv(lines) {
  const field = (value) => {
    const text = value === null || typeof value === "object" ? "" : String(value);
    return /[",\r\n]/.test(text) ? `"${text.replaceAll('"', '""')}"` : text;
  };
  return lines.map((line) => `${line.map(field).join(",")}\r\n`).join("");
}

addEventListener("DOMContentLoaded", async () => {
  const el = document.getElementById("browse");
  const status = el.querySelector(".browse__status");
  const progress = el.querySelector("progress");
  const stage = el.querySelector(".browse__stage");
  // The tables named after classes of the repository's schema, each with the address of its class's page.
  const classes = new Map(JSON.parse(el.dataset.classes || "[]").map(({ table, href }) => [table, href]));
  // An element with its properties and children. A name with a hyphen is an
  // attribute, a list of children is taken apart, and an empty child is left out.
  const tidy = (children) => children.flat(Infinity).filter((child) => child !== null && child !== undefined && child !== false && child !== "");
  const make = (tag, props = {}, ...children) => {
    const node = document.createElement(tag);
    for (const [name, value] of Object.entries(props)) {
      if (name.includes("-") || name === "role") node.setAttribute(name, value);
      else node[name] = value;
    }
    node.append(...tidy(children));
    return node;
  };
  const heading = (words) => make("h2", { tabIndex: -1 }, words);
  const muted = (words) => make("span", { className: "muted" }, words);
  const plain = (value) => (value !== null && typeof value === "object" && !Array.isArray(value) ? value : {});
  // A value that can be written and can name a row: text or a number, and no null or blob.
  const scalar = (value) => ["string", "number", "bigint"].includes(typeof value);

  // The worker, and a promise for each answer it owes. stop() ends it, with
  // whatever it is running, and starts another on the same database.
  const waiting = new Map();
  let worker, opened;
  let asked = 0;
  const ask = (message) =>
    new Promise((resolve, reject) => {
      waiting.set(++asked, { resolve, reject });
      worker.postMessage({ id: asked, ...message });
    });
  const drop = (why) => {
    for (const { reject } of waiting.values()) reject(new Error(why));
    waiting.clear();
  };
  const start = () => {
    const here = (url) => new URL(url, location.href).href;
    // The worker loads SQLite from beside itself, and is told only which release.
    const release = (url) => new URL(url, location.href).searchParams.get("v");
    worker = new Worker(el.dataset.worker, { type: "module" });
    worker.addEventListener("message", ({ data: { id, progress: loaded, error, ...answer } }) => {
      if (loaded !== undefined) return void (progress.value = loaded);
      // An answer nobody waits for is one that drop() gave up on.
      const { resolve, reject } = waiting.get(id) ?? {};
      waiting.delete(id);
      if (error === undefined) resolve?.(answer);
      else reject?.(new Error(error));
    });
    worker.addEventListener("error", (event) => drop(event.message || "The page's worker did not start."));
    opened = ask({ open: { url: here(el.dataset.src), size: Number(el.dataset.bytes), engine: release(el.dataset.engine), wasm: release(el.dataset.wasm) } });
    // A view that asks for rows hears of a database that did not open.
    opened.catch(() => {});
  };
  const stop = () => {
    worker.terminate();
    drop("Stopped.");
    start();
  };
  const run = async (sql, bind = [], limit = Infinity) => {
    await opened;
    return ask({ sql, bind, limit });
  };

  // What the database holds: each table and view by name, with its columns,
  // its key, the rows its columns point at, the columns that point at it and
  // the index a search of it uses. The metadata adds what it says of each.
  const tables = new Map();
  const learn = async (about) => {
    const main = "t.schema = 'main' and t.name not like 'sqlite\\_%' escape '\\'";
    const listed = await run(`select t.name, t.type from pragma_table_list t where ${main} order by t.name collate nocase`);
    // Every column in one statement. A virtual table whose module this build
    // of SQLite lacks stops it, and then each table is asked by itself.
    const columns = await run(`select t.name, c.name, c.type, c.pk, c.hidden from pragma_table_list t, pragma_table_xinfo(t.name) c where ${main} order by t.name, c.cid`).then(
      (answer) => answer.rows,
      async () => (await Promise.all(listed.rows.map(([name]) => run("select ?1, name, type, pk, hidden from pragma_table_xinfo(?1) order by cid", [name]).then((answer) => answer.rows, () => [])))).flat(),
    );
    for (const [name, kind] of listed.rows) {
      // A hidden column of a virtual table is its own working, not data. A table that gives no column cannot be read, and is left out.
      const own = columns.filter(([table, , , , hidden]) => table === name && hidden !== 1).map(([, column, type, pk]) => ({ name: column, type, pk }));
      if (own.length) tables.set(name, { name, kind, columns: own, key: [], links: [], about: plain(about[name]) });
    }
    // The tables named after a virtual table that was left out are its own working too.
    const unread = listed.rows.filter(([name, kind]) => kind === "virtual" && !tables.has(name)).map(([name]) => `${name}_`);
    const lower = new Map([...tables.values()].map((table) => [table.name.toLowerCase(), table]));
    const column = (table, name) => table.columns.find((c) => c.name.toLowerCase() === String(name).toLowerCase());
    for (const table of tables.values()) {
      const key = table.columns.filter((c) => c.pk).sort((a, b) => a.pk - b.pk);
      // A table with no declared key has SQLite's own row number, under whichever of its three names no column has taken.
      const free = table.kind === "view" ? undefined : ["rowid", "_rowid_", "oid"].find((name) => !column(table, name));
      if (key.length) table.key = key.map((c) => ({ name: c.name, sql: quote(c.name) }));
      else if (free) table.key = [{ name: (table.rowid = free), sql: free }];
      table.label = labelled(table.columns.map((c) => c.name), table.about.label_column);
      table.hidden = table.kind === "shadow" || table.about.hidden === true || unread.some((start) => table.name.startsWith(start));
    }
    // A foreign key of one column. Its other end is the column it names, else the one column of that table's key.
    const points = await run(`select t.name, f.id, f."table", f."from", f."to" from pragma_table_list t, pragma_foreign_key_list(t.name) f where ${main} and t.type = 'table'`);
    for (const [name, id, target, from, to] of points.rows) {
      if (points.rows.filter((other) => other[0] === name && other[1] === id).length > 1) continue;
      const table = tables.get(name);
      const other = lower.get(String(target).toLowerCase());
      const source = table && column(table, from);
      const end = other && (to === null ? other.key.length === 1 && column(other, other.key[0].name) : column(other, to));
      if (!source || !end) continue;
      // A row is found by its key. A row named by another of its columns is found through a filter.
      source.ref = { table: other.name, column: end.name, keyed: other.key.length === 1 && other.key[0].name === end.name };
      other.links.push({ table: name, column: source.name, to: end.name });
    }
    const virtual = await run("select name, sql from sqlite_master where type = 'table' and sql like 'create virtual table%'");
    for (const [name, sql] of virtual.rows) {
      const index = tables.get(name);
      const made = indexed(sql);
      if (!index || !made) continue;
      // An index answers a search of its own rows, and of the table it covers, whose rows it knows by number.
      index.search = { index: name };
      const covered = made.content && lower.get(made.content.toLowerCase());
      if (!covered) continue;
      index.hidden = true;
      covered.search ??= { index: name, on: made.rowid ? quote(made.rowid) : "rowid" };
    }
  };
  // How many rows each table has, counted once, since the database never changes under the page.
  let counting;
  const counts = () => (counting ??= Promise.all([...tables.values()].map((table) => run(`select count(*) from ${quote(table.name)}`).then((answer) => (table.rows = answer.rows[0][0]), () => {}))));

  // A value as the page shows it: a blob as its size, a web address as a
  // link, and a value that names another row as a link to that row, under
  // the row's label where it has one. `whole` shows all of a long text, and
  // `link: false` writes text alone.
  const shown = (value, { column, labels, whole, link = true } = {}) => {
    if (value === null) return whole ? [muted("null")] : [];
    if (!scalar(value)) return [muted(`${count(value.bytes, "byte")} of binary data`)];
    const words = String(value);
    if (link && column?.ref) {
      const href = column.ref.keyed ? address([column.ref.table, words]) : address([column.ref.table], [[filterKey(column.ref.column), words]]);
      const label = labels?.get(words);
      return scalar(label) && String(label) !== words ? [make("a", { href }, String(label)), " ", muted(words)] : [make("a", { href }, words)];
    }
    if (link && /^https?:\/\/\S+$/.test(words)) return [make("a", { href: words }, words)];
    return [!whole && words.length > LONG ? `${words.slice(0, LONG)}…` : words];
  };
  // The label of each row a column's values name, by the value, where that table's rows have a label.
  const labels = async (column, values) => {
    const target = column.ref && tables.get(column.ref.table);
    const wanted = [...new Set(values.filter(scalar))];
    if (!target?.label || target.label === column.ref.column || !wanted.length) return new Map();
    const at = quote(column.ref.column);
    const sql = `select ${at}, ${quote(target.label)} from ${quote(target.name)} where ${at} in (${wanted.map((_, i) => `?${i + 1}`).join(", ")})`;
    return run(sql, wanted).then((answer) => new Map(answer.rows.map(([value, label]) => [String(value), label])), () => new Map());
  };
  // A table of results in a region that scrolls sideways, which takes the keyboard's focus while it does.
  const grid = (label, heads, lines) => make("div", { className: "browse__scroll", role: "region", "aria-label": label }, make("table", {}, make("thead", {}, make("tr", {}, heads)), make("tbody", {}, lines)));
  // A cell. A number that names no other row is set to the right, and a long value is given room and wraps.
  const cell = (value, inside, column) => {
    const made = make("td", {}, inside);
    if (!column?.ref && ["number", "bigint"].includes(typeof value)) made.className = "num";
    else if (made.textContent.length > 40) made.className = "wide";
    return made;
  };
  const reach = () => {
    for (const region of el.querySelectorAll(".browse__scroll")) {
      if (region.scrollWidth > region.clientWidth) region.setAttribute("tabindex", "0");
      else region.removeAttribute("tabindex");
    }
  };
  // A button that writes a statement's rows to a file for the reader to keep, and a place that says how it went.
  const save = (name, sql, bind) => {
    const button = make("button", { type: "button" }, "Download CSV");
    const said = make("span", { className: "muted", role: "status" });
    button.addEventListener("click", async () => {
      button.disabled = true;
      try {
        const answer = await run(sql, bind, SAVED);
        const file = make("a", { href: URL.createObjectURL(new Blob([csv([answer.columns, ...answer.rows])], { type: "text/csv" })), download: `${name.replace(/[^\w.-]+/g, "_")}.csv`, hidden: true });
        el.append(file);
        file.click();
        file.remove();
        setTimeout(() => URL.revokeObjectURL(file.href), 60000);
        said.textContent = answer.more ? `The file holds the first ${count(SAVED, "row")}.` : "";
      } catch (error) {
        said.textContent = `No file was written. ${error.message}`;
      }
      button.disabled = false;
    });
    return [button, said];
  };

  // The tables, with a box that finds one by its name where there are many.
  // Search indexes and the tables the metadata hides are listed apart, closed.
  const tablesView = async () => {
    await counts();
    const line = (table) =>
      make(
        "li",
        {},
        make("a", { href: address([table.name]) }, table.name),
        table.rows === undefined ? null : [" ", make("span", { className: "count" }, count(table.rows, "row"))],
        table.kind === "view" ? [" ", make("span", { className: "chip" }, "view")] : null,
        classes.has(table.name) ? [" ", make("a", { className: "chip", href: classes.get(table.name), "aria-label": `The class ${table.name} in the schema` }, "class")] : null,
        typeof table.about.description === "string" ? make("p", { className: "muted" }, table.about.description) : null,
      );
    const open = [...tables.values()].filter((table) => !table.hidden);
    const kept = [...tables.values()].filter((table) => table.hidden);
    const lines = open.map(line);
    const tally = make("p", { className: "muted", role: "status" }, count(open.length, "table"));
    const find = make("input", { type: "search", placeholder: "Find a table", autocomplete: "off", "aria-label": "Find a table by its name", "data-key": "find" });
    find.addEventListener("input", () => {
      const want = find.value.trim().toLowerCase();
      for (const [i, table] of open.entries()) lines[i].hidden = !table.name.toLowerCase().includes(want);
      tally.textContent = want ? `${numeral.format(lines.filter((item) => !item.hidden).length)} of ${count(open.length, "table")}` : count(open.length, "table");
    });
    return [
      heading("Tables"),
      make("div", { className: "browse__bar" }, open.length > 10 ? find : null, tally),
      make("ul", { className: "browse__tables" }, lines),
      kept.length ? make("details", {}, make("summary", {}, `${count(kept.length, "table")} kept out of the list`), make("ul", { className: "browse__tables" }, kept.map(line))) : null,
    ];
  };

  // A table's rows, a page at a time.
  const rowsView = async (table, options) => {
    const state = reading(table, options);
    // This view's address with some of what it asks changed. A change other than of the page starts at the first.
    const link = (change) => {
      const to = { ...state, page: 1, ...change };
      return address([table.name], [
        ...(to.search ? [["_search", to.search]] : []),
        ...to.filters.map(({ key, value }) => [key, value]),
        ...(to.asked ? [[to.descending ? "_sort_desc" : "_sort", to.asked]] : []),
        ...to.added.map((name) => ["_facet", name]),
        ...(to.page > 1 ? [["_page", String(to.page)]] : []),
      ]);
    };
    const columns = table.columns.map((column) => quote(column.name)).join(", ");
    const offset = table.rowid ? 1 : 0;
    // The page of rows, how many rows there are in all, and each counted column's values, most common first.
    const read = () => {
      const { bind, put } = binder();
      const from = `from ${quote(table.name)}${where(table, state, put)}`;
      return Promise.all([
        run(`select ${table.rowid ? `${table.rowid}, ` : ""}${columns} ${from}${order(table, state)} limit ${PAGE + 1} offset ${(state.page - 1) * PAGE}`, bind, PAGE),
        run(`select count(*) ${from}`, bind),
        ...state.facets.map((name) => run(`select ${quote(name)}, count(*) ${from} group by 1 order by 2 desc, 1 limit ${COUNTED + 1}`, bind, COUNTED)),
      ]);
    };
    // A search the index cannot read is made again as a plain one.
    const [page, all, ...values] = await read().catch((error) => {
      if (!state.search || !table.search) throw error;
      state.plain = true;
      return read();
    });
    const total = all.rows[0][0];
    const named = await Promise.all(table.columns.map((column, i) => labels(column, page.rows.map((line) => line[offset + i]))));
    const valueNames = await Promise.all(state.facets.map((name, i) => labels(table.columns.find((column) => column.name === name), values[i].rows.map(([value]) => value))));

    // A row's own page is found by its key. The key's cell links to it, where
    // the key is one column that points at no other table. A row with any
    // other key has a first cell for the link.
    const keyOf = (line) => table.key.map((part) => (part.name === table.rowid ? line[0] : line[offset + table.columns.findIndex((column) => column.name === part.name)]));
    const own = (line) => (table.key.length && keyOf(line).every(scalar) ? address([table.name, ...keyOf(line).map(String)]) : null);
    const single = table.key.length === 1 && !table.rowid && !table.columns.find((column) => column.name === table.key[0].name).ref ? table.key[0].name : null;
    const first = table.key.length > 0 && !single;
    const heads = table.columns.map((column) => {
      const mine = state.sort === column.name;
      // A column's heading sorts by it, then the other way, then as the table is.
      const next = !mine ? { asked: column.name, descending: false } : state.descending ? { asked: undefined, descending: false } : { asked: column.name, descending: true };
      const head = make("th", { scope: "col" }, make("a", { href: link(next), "data-key": `sort ${column.name}` }, column.name));
      if (mine) head.setAttribute("aria-sort", state.descending ? "descending" : "ascending");
      return head;
    });
    const lines = page.rows.map((line) =>
      make(
        "tr",
        {},
        first ? make("td", {}, own(line) ? make("a", { href: own(line) }, keyOf(line).join(", ")) : null) : null,
        table.columns.map((column, i) => cell(line[offset + i], column.name === single && own(line) ? make("a", { href: own(line) }, String(line[offset + i])) : shown(line[offset + i], { column, labels: named[i] }), column)),
      ),
    );
    const skipped = (state.page - 1) * PAGE;
    const span = (from, n) => `Rows ${numeral.format(from + 1)} to ${numeral.format(from + n)}`;
    const tally = !page.rows.length ? (total ? `No rows this far into ${count(total, "row")}.` : "No rows.") : state.page === 1 && !page.more ? `${count(total, "row")}.` : `${span(skipped, page.rows.length)} of ${numeral.format(total)}.`;

    const box = make("input", { type: "search", value: state.search, placeholder: "Search these rows", autocomplete: "off", "aria-label": `Search the rows of ${table.name}`, "data-key": "search" });
    const search = make("form", { className: "browse__bar", role: "search" }, box, make("button", { type: "submit" }, "Search"));
    search.addEventListener("submit", (event) => {
      event.preventDefault();
      location.hash = link({ search: box.value.trim() });
    });
    const pick = make("select", { "aria-label": "The column to test" }, table.columns.map((column) => make("option", {}, column.name)));
    const how = make("select", { "aria-label": "How to test it" }, Object.entries(HOW).map(([key, [words]]) => make("option", { value: key }, words)));
    const against = make("input", { type: "text", autocomplete: "off", "aria-label": "The value to test it against" });
    const filter = make("form", { className: "browse__bar" }, pick, how, against, make("button", { type: "submit" }, "Add the filter"));
    how.addEventListener("change", () => (against.hidden = valueless(how.value)));
    filter.addEventListener("submit", (event) => {
      event.preventDefault();
      location.hash = link({ filters: [...state.filters, { key: filterKey(pick.value, how.value), value: valueless(how.value) ? "1" : against.value }] });
    });
    const chips = state.filters.map((applied, i) => {
      const words = `${applied.column} ${HOW[applied.how][0]}${valueless(applied.how) ? "" : ` ${applied.value}`}`;
      return make("li", { className: "chip" }, words, " ", make("a", { href: link({ filters: state.filters.filter((_, j) => j !== i) }), "aria-label": `Remove the filter: ${words}` }, "×"));
    });
    const facets = state.facets.map((name, i) => {
      const off = state.added.includes(name) ? make("a", { href: link({ added: state.added.filter((other) => other !== name) }), "aria-label": `Stop counting the values of ${name}` }, "×") : null;
      const items = values[i].rows.map(([value, n]) => {
        // A value's link filters the rows to it, unless they are already.
        const key = filterKey(name, value === null ? "isnull" : "exact");
        const to = value === null ? "1" : String(value);
        const label = valueNames[i].get(to);
        const words = value === null ? "null" : !scalar(value) ? "binary data" : String(scalar(label) ? label : value).slice(0, LONG);
        const free = (value === null || scalar(value)) && !state.filters.some((applied) => applied.key === key && applied.value === to);
        return make("li", {}, free ? make("a", { href: link({ filters: [...state.filters, { key, value: to }] }) }, words) : words, " ", make("span", { className: "count" }, numeral.format(n)));
      });
      return make("div", {}, make("h3", {}, name, off ? [" ", off] : null), make("ul", {}, items), values[i].more ? make("p", { className: "muted" }, `The ${COUNTED} most common.`) : null);
    });
    // Each column: its type, what the metadata says of it, the table it points at, and a link that counts its values.
    const described = plain(table.about.columns);
    const about = table.columns.map((column) => {
      const on = state.added.includes(column.name);
      const toggle = state.facets.includes(column.name) && !on ? null : make("a", { href: link({ added: on ? state.added.filter((other) => other !== column.name) : [...state.added, column.name] }) }, on ? "Stop counting its values" : "Count its values");
      return [
        make("dt", {}, column.name, column.type ? [" ", muted(column.type.toLowerCase())] : null),
        make("dd", {}, typeof described[column.name] === "string" ? `${described[column.name]} ` : null, column.ref ? ["Names a row of ", make("a", { href: address([column.ref.table]) }, column.ref.table), ". "] : null, toggle),
      ];
    });
    // Every row the view asks for, as a file, and as a statement the reader may change.
    const file = binder();
    const every = (put) => `select ${columns} from ${quote(table.name)}${where(table, state, put)}${order(table, state)}`;
    return [
      heading(table.name),
      typeof table.about.description === "string" ? make("p", {}, table.about.description) : null,
      classes.has(table.name)
        ? make("p", { className: "muted" }, "Named after the class ", make("a", { href: classes.get(table.name) }, table.name), /schema$/i.test(el.dataset.schema) ? " of the " : " of the schema ", make("a", { href: el.dataset.schemaHref }, el.dataset.schema), ".")
        : null,
      search,
      make("details", {}, make("summary", {}, "Add a filter"), filter),
      make("details", {}, make("summary", {}, "Columns"), make("dl", { className: "browse__columns" }, about)),
      chips.length ? make("ul", { className: "browse__chips", "aria-label": "The filters on these rows" }, chips) : null,
      facets.length ? make("div", { className: "browse__facets" }, facets) : null,
      make("p", { className: "muted" }, tally),
      page.rows.length ? grid(`The rows of ${table.name}`, [first ? make("th", { scope: "col" }, "Row") : null, heads], lines) : null,
      state.page > 1 || page.more
        ? make(
            "nav",
            { className: "pager", "aria-label": "More rows" },
            state.page > 1 ? make("a", { rel: "prev", href: link({ page: state.page - 1 }) }, muted("Previous"), span(skipped - PAGE, PAGE)) : make("span"),
            page.more ? make("a", { rel: "next", href: link({ page: state.page + 1 }) }, muted("Next"), span(skipped + PAGE, Math.min(PAGE, total - skipped - PAGE))) : null,
          )
        : null,
      make("p", { className: "browse__bar" }, make("a", { href: address([], [["sql", every(literal)]]) }, "Open as SQL"), save(table.name, every(file.put), file.bind)),
    ];
  };

  // One row: each column's value in full, then the rows of other tables that point at it.
  const rowView = async (table, key) => {
    const back = make("p", { className: "eyebrow" }, make("a", { href: address([table.name]) }, table.name));
    const none = [back, heading("No such row"), make("p", {}, `${table.name} has no row with the key ${key.join(", ")}.`)];
    if (key.length !== table.key.length) return none;
    const { bind, put } = binder();
    const tests = table.key.map((part, i) => same(part.sql, put, key[i]));
    const answer = await run(`select ${table.columns.map((column) => quote(column.name)).join(", ")} from ${quote(table.name)} where ${tests.join(" and ")}`, bind, 1);
    if (!answer.rows.length) return none;
    const [values] = answer.rows;
    const value = (name) => values[table.columns.findIndex((column) => column.name === name)];
    const named = await Promise.all(table.columns.map((column, i) => labels(column, [values[i]])));
    const pointing = await Promise.all(
      table.links.map(async ({ table: from, column, to }) => {
        if (!scalar(value(to))) return null;
        const n = await run(`select count(*) from ${quote(from)} where ${quote(column)} = ?1`, [value(to)]).then((counted) => counted.rows[0][0], () => 0);
        return n ? make("li", {}, make("a", { href: address([from], [[filterKey(column), String(value(to))]]) }, count(n, "row")), ` of ${from}, by ${column}`) : null;
      }),
    );
    return [
      back,
      heading(String(scalar(value(table.label)) ? value(table.label) : key.join(", "))),
      make("dl", { className: "browse__row" }, table.columns.map((column, i) => [make("dt", {}, column.name), make("dd", {}, shown(values[i], { column, labels: named[i], whole: true }))])),
      tidy(pointing).length ? [make("h3", {}, "Rows that point at this one"), make("ul", {}, pointing)] : null,
    ];
  };

  // The reader's own statement. One an address carries is put in the box and
  // waits for Run, so a link never runs a statement by itself, and its rows
  // are written as text alone. Stop ends a statement that runs too long.
  const sqlView = (statement) => {
    const example = [...tables.values()].find((table) => !table.hidden);
    const box = make("textarea", { value: statement, rows: 6, spellcheck: false, placeholder: example ? `select * from ${quote(example.name)} limit 10` : "", "aria-label": "A statement in SQL, to run on this database" });
    const halt = make("button", { type: "button", hidden: true }, "Stop");
    const said = make("p", { className: "muted", role: "status" });
    const out = make("div");
    const form = make("form", {}, box, make("div", { className: "browse__bar" }, make("button", { type: "submit" }, "Run"), halt, said));
    form.addEventListener("submit", async (event) => {
      event.preventDefault();
      // The address keeps the statement, so a link to it opens the box filled in.
      history.replaceState(null, "", address([], [["sql", box.value]]));
      halt.hidden = false;
      said.textContent = "Running.";
      out.replaceChildren();
      try {
        const answer = await run(box.value, [], SHOWN);
        said.textContent = !answer.columns.length ? "The statement gave no rows." : answer.more ? `The first ${count(SHOWN, "row")}. A file takes up to ${numeral.format(SAVED)}.` : `${count(answer.rows.length, "row")}.`;
        const heads = answer.columns.map((name) => make("th", { scope: "col" }, name));
        const lines = answer.rows.map((line) => make("tr", {}, line.map((value) => cell(value, shown(value, { link: false })))));
        if (heads.length) out.replaceChildren(grid("The statement's rows", heads, lines), make("p", { className: "browse__bar" }, save(el.dataset.name, box.value, [])));
        reach();
      } catch (error) {
        said.textContent = "";
        out.replaceChildren(make("p", { className: "alert" }, error.message));
      }
      halt.hidden = true;
    });
    halt.addEventListener("click", stop);
    box.addEventListener("keydown", (event) => {
      if (event.key === "Enter" && (event.ctrlKey || event.metaKey)) form.requestSubmit();
    });
    return [heading("SQL"), make("p", {}, "The page holds a copy of the database, opened for reading alone. Ctrl and Enter run the statement too."), form, out];
  };

  // The view the address names. A later address overtakes one still being
  // read. Once a view replaces another, the keyboard's focus goes to its
  // heading, or stays on a control both have, such as a column's sort link.
  const tabs = make("nav", { className: "seg", "aria-label": "What to browse" }, make("a", { href: address([]) }, "Tables"), make("a", { href: address([], [["sql", ""]]) }, "SQL"));
  let turn = 0;
  const draw = async () => {
    const at = route(location.hash);
    if (!at) return;
    const mine = ++turn;
    const held = stage.contains(document.activeElement) ? document.activeElement.dataset.key : undefined;
    const [name, ...key] = at.parts;
    const own = name === undefined && at.options.has("sql");
    const pick = () => {
      if (own) return sqlView(at.options.get("sql"));
      if (name === undefined) return tablesView();
      if (!tables.has(name)) return [heading("No such table"), make("p", {}, `This database has no table named ${name}.`)];
      return key.length ? rowView(tables.get(name), key) : rowsView(tables.get(name), at.options);
    };
    const view = await Promise.resolve().then(pick).catch((error) => [heading("That did not work"), make("p", { className: "alert" }, error.message)]);
    if (mine !== turn) return;
    const replaced = stage.hasChildNodes();
    stage.replaceChildren(...tidy(view));
    // The tab of the view, or of the views the address is among.
    for (const [i, tab] of [...tabs.children].entries()) {
      if (own === (i === 1)) tab.setAttribute("aria-current", name === undefined ? "page" : "true");
      else tab.removeAttribute("aria-current");
    }
    reach();
    if (replaced) ((held && stage.querySelector(`[data-key="${CSS.escape(held)}"]`)) || stage.querySelector("h2"))?.focus();
  };

  start();
  status.textContent = `Loading the database, ${el.dataset.size}.`;
  progress.hidden = false;
  let engine;
  try {
    const metadata = el.dataset.metadata ? fetch(el.dataset.metadata).then((answer) => (answer.ok ? answer.json() : {})).catch(() => ({})) : {};
    engine = await opened;
    await learn(plain(plain(plain(plain(await metadata).databases)[el.dataset.name]).tables));
  } catch (error) {
    stage.replaceChildren(make("p", { className: "alert" }, "The database did not load, so this page cannot show it. The link above still downloads it. ", muted(error.message)));
    return;
  } finally {
    status.textContent = "";
    progress.hidden = true;
  }
  el.querySelector(".browse__top").prepend(tabs);
  // The engine names its own release, so the page says what runs it.
  if (typeof engine.version === "string") el.querySelector(".browse__top").append(make("p", { className: "browse__engine muted" }, `SQLite Wasm ${engine.version} runs this page in your browser.`));
  for (const [target, type] of [[window, "resize"], [document, "displaychange"]]) target.addEventListener(type, reach);
  addEventListener("hashchange", draw);
  draw();
});
