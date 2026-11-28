// ztask Monday.com scraper — READ-ONLY. It never clicks, types into or posts to Monday.
//
// Run by `ztask scrape` from inside .ztask/scripts (Node >= 22.18 runs .ts directly):
//   node monday-scrape.ts --config ../config.json --items ../snapshots/request.json \
//        --out ../snapshots/latest.json [--discover] [--url <board>] [--debug]
//
//   --items     JSON array [{ task, id, url }] of Monday items linked to local tasks:
//               their description and updates are read.
//   --discover  also read the board (config.board_url / --url) and return the items
//               assigned to config.user, so ztask can import them as local tasks.
//
// What is read, and where, comes from a layout JSON file: selectors/monday.json next to this
// script, with config.selectors_file merged over it (and the legacy inline config.selectors
// over that). See selectors/monday.json for the format.
//
// Strategies:
//   1. Monday GraphQL API (read queries only) when $MONDAY_API_TOKEN (config.api.token_env) is set.
//   2. Playwright reading the pages:
//      - browser.mode = "cdp": attach to YOUR running Chrome/Edge started with
//        --remote-debugging-port=9222 and reuse its Monday session.
//      - browser.mode = "persistent" (default): a real browser window with a profile kept in
//        .ztask/browser-profile; log in once and it is remembered.
//
// Output JSON (--out): { source, user, scraped_at, items: [{ id, name, url, board, status, priority,
//   fields: {<name>: <value>}, description, updates: [{id, author, created_at, text}] }] }
// Progress messages go to stderr.

import { chromium } from "playwright";
import type { Browser, BrowserContext, Page } from "playwright";
import { readFileSync, writeFileSync, mkdirSync, existsSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

interface Selectors {
  row: string;
  rowName: string;
  cell: string;
  cellText: string;
  update: string;
  updateAuthor: string;
  updateTime: string;
  updateBody: string;
  updateExpander: string;
  updatesLoading: string;
  updatesList: string;
  description: string;
  itemTitle: string;
  boardName: string;
  scroller: string;
}

interface FieldSpec {
  /** column ids or titles, case-insensitive, * = wildcard */
  columns: string[];
  /** drop the trailing color word of status/label cells ("Done green-shadow" -> "Done") */
  strip_color?: boolean;
  /** value -> replacement, keys compared normalized (lowercase, no emoji/punctuation) */
  map?: Record<string, string>;
}

interface Layout {
  selectors: Selectors;
  fields: Record<string, FieldSpec>;
  match_user_in: string[];
  empty_values: string[];
  value_cleanup: string[];
}

interface Config {
  board_url?: string;
  user?: string;
  /** absolute path of a layout file merged over selectors/monday.json */
  selectors_file?: string;
  browser?: {
    mode?: "cdp" | "persistent";
    cdp_url?: string;
    channel?: string;
    profile_dir?: string;
    headless?: boolean;
    login_timeout_sec?: number;
  };
  api?: { token_env?: string };
  /** legacy inline selector overrides */
  selectors?: Partial<Selectors>;
}

interface Update {
  id: string;
  author: string;
  created_at: string;
  text: string;
}

interface Item {
  id: string;
  name: string;
  url: string;
  board: string;
  status: string;
  priority: string;
  fields: Record<string, string>;
  description: string;
  updates: Update[];
}

interface Wanted {
  task?: string;
  id?: string;
  url?: string;
}

function parseArgs(argv: string[]): Record<string, string | boolean> {
  const out: Record<string, string | boolean> = {};
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (!a.startsWith("--")) continue;
    const next = argv[i + 1];
    if (next === undefined || next.startsWith("--")) out[a.slice(2)] = true;
    else {
      out[a.slice(2)] = next;
      i++;
    }
  }
  return out;
}

function log(msg: string): void {
  process.stderr.write(`[ztask-scraper] ${msg}\n`);
}

const boardIdOf = (url: string): string => url.match(/\/boards\/(\d+)/)?.[1] ?? "";
const itemIdOf = (url: string): string => url.match(/\/pulses\/(\d+)/)?.[1] ?? "";

// ---------------------------------------------------------------- layout

const here = dirname(fileURLToPath(import.meta.url));

function readJson(path: string): any {
  try {
    return JSON.parse(readFileSync(path, "utf8"));
  } catch (err) {
    throw new Error(`cannot read layout ${path}: ${err instanceof Error ? err.message : String(err)}`);
  }
}

/** selectors/monday.json, then the user's file (selectors per key, fields per name), then inline selectors. */
function loadLayout(cfg: Config): Layout {
  const base = readJson(resolve(here, "selectors", "monday.json"));
  const user = cfg.selectors_file ? readJson(cfg.selectors_file) : {};
  if (cfg.selectors_file) log(`layout: ${cfg.selectors_file} over the defaults`);
  const pick = <T>(k: string, fallback: T): T => (user[k] !== undefined ? user[k] : base[k] ?? fallback);
  return {
    selectors: { ...base.selectors, ...(user.selectors ?? {}), ...(cfg.selectors ?? {}) },
    fields: { ...(base.fields ?? {}), ...(user.fields ?? {}) },
    match_user_in: pick("match_user_in", []),
    empty_values: pick("empty_values", []),
    value_cleanup: pick("value_cleanup", []),
  };
}

// Shared by Node (API strategy) and the page (it is sent as source text, so it must be self-contained).
function fieldTools(L: Omit<Layout, "selectors">) {
  const norm = (s: string) =>
    s
      .toLowerCase()
      .replace(/[^\p{L}\p{N}\s]/gu, " ")
      .replace(/\s+/g, " ")
      .trim();
  const glob = (pat: string, s: string) => {
    const re = "^" + pat.toLowerCase().replace(/[.+?^${}()|[\]\\]/g, "\\$&").replace(/\*/g, ".*") + "$";
    return new RegExp(re, "u").test(s.toLowerCase());
  };
  const empties = L.empty_values.map((r) => new RegExp(r, "iu"));
  const cleanups = L.value_cleanup.map((r) => new RegExp(r, "giu"));
  /** which field names a column (by id or title) belongs to */
  const fieldsFor = (colId: string, title: string): string[] =>
    Object.entries(L.fields)
      .filter(([, f]) => (f.columns ?? []).some((p) => (colId && glob(p, colId)) || (title && glob(p, title))))
      .map(([name]) => name);
  const clean = (field: string, raw: string): string => {
    const f = L.fields[field];
    let v = raw.replace(/\s+/g, " ").trim();
    for (const c of cleanups) v = v.replace(c, "").trim();
    if (empties.some((e) => e.test(v))) return "";
    if (f?.strip_color && v.includes(" ")) v = v.replace(/\s+[a-z]+(?:[-_][a-z]+)*$/, "").trim();
    if (f?.map) {
      const key = norm(v);
      for (const [k, out] of Object.entries(f.map)) if (norm(k) === key) return out;
    }
    return v;
  };
  return { fieldsFor, clean };
}

// Runs in the page: read a board row's cells into named fields.
function readRow(row: Element, L: Layout): { name: string; fields: Record<string, string>; cells: string[] } {
  const tools = fieldTools(L);
  const text = (el: Element) => (el.textContent ?? "").replace(/\s+/g, " ").trim();
  const srOf = (el: Element) => {
    const parts = Array.from(el.querySelectorAll(L.selectors.cellText)).map(text);
    return (parts.length ? parts.join(" ") : text(el)).trim();
  };
  const seen = new Set<string>();
  const cells: { colId: string; sr: string }[] = [];
  for (const c of Array.from(row.querySelectorAll(L.selectors.cell))) {
    const colId = (String((c as HTMLElement).className).match(/col-identifier-(\S+)/) ?? [])[1] ?? "";
    if (!colId || seen.has(colId)) continue;
    seen.add(colId);
    cells.push({ colId, sr: srOf(c) });
  }
  let name = cells.find((c) => c.colId === "name")?.sr ?? "";
  if (!name) {
    const n = row.querySelector(L.selectors.rowName);
    name = n ? text(n) : "";
  }
  const fields: Record<string, string> = {};
  const values: string[] = [];
  for (const c of cells) {
    if (c.colId === "name") continue;
    // "<column title> <item name> <value>"
    const at = name ? c.sr.indexOf(name) : -1;
    const title = at > 0 ? c.sr.slice(0, at).trim() : "";
    const value = at >= 0 ? c.sr.slice(at + name.length).trim() : c.sr;
    if (value) values.push(value);
    for (const f of tools.fieldsFor(c.colId, title)) {
      if (fields[f]) continue;
      const v = tools.clean(f, value);
      if (v) fields[f] = v;
    }
  }
  return { name, fields, cells: values };
}

/** page.evaluate with the row reader available as `readRow` (sent as an expression string). */
async function inPage<A, R>(page: Page, fn: (arg: A) => R, arg: A): Promise<R> {
  const src = `(() => { const fieldTools = ${fieldTools.toString()}; const readRow = ${readRow.toString()}; return (${fn.toString()})(${JSON.stringify(arg)}); })()`;
  return page.evaluate(src) as Promise<R>;
}

// ---------------------------------------------------------------- API strategy (read-only queries)

async function gql(token: string, query: string, variables: Record<string, unknown>): Promise<any> {
  const res = await fetch("https://api.monday.com/v2", {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: token, "API-Version": "2024-10" },
    body: JSON.stringify({ query, variables }),
  });
  const body: any = await res.json();
  if (!res.ok || body.errors) throw new Error(`monday api error: ${JSON.stringify(body.errors ?? body)}`);
  return body.data;
}

const ITEM_FIELDS = `id name url board { name } column_values { id text type column { title } }
  updates(limit: 25) { id text_body created_at creator { name } }`;

function apiItem(r: any, L: Layout): Item {
  const tools = fieldTools(L);
  const cols: any[] = r.column_values ?? [];
  const fields: Record<string, string> = {};
  for (const c of cols)
    for (const f of tools.fieldsFor(String(c.id ?? ""), String(c.column?.title ?? ""))) {
      if (fields[f]) continue;
      const v = tools.clean(f, String(c.text ?? ""));
      if (v) fields[f] = v;
    }
  const longText =
    cols.find((c) => c.type === "long_text" && /descri/i.test(c.column?.title ?? "")) ?? cols.find((c) => c.type === "long_text");
  return {
    id: String(r.id),
    name: r.name ?? "",
    url: r.url ?? "",
    board: r.board?.name ?? "",
    status: fields.status ?? cols.find((c) => c.type === "status")?.text ?? "",
    priority: fields.priority ?? "",
    fields,
    description: longText?.text ?? "",
    updates: (r.updates ?? []).map((u: any) => ({
      id: String(u.id),
      author: u.creator?.name ?? "",
      created_at: u.created_at ?? "",
      text: (u.text_body ?? "").trim(),
    })),
  };
}

/** whole-word, case-insensitive: "Source Of Goo" must not match "Source Of Good" */
function userMatcher(user: string): RegExp {
  const esc = user.trim().replace(/[.*+?^${}()|[\]\\]/g, "\\$&").replace(/\s+/g, "\\s+");
  return new RegExp(`(^|[^\\p{L}\\p{N}])${esc}($|[^\\p{L}\\p{N}])`, "iu");
}

async function viaApi(token: string, wanted: Wanted[], discoverBoard: string, user: string, L: Layout): Promise<{ items: Item[]; user: string }> {
  const items: Item[] = [];
  const ids = wanted.map((w) => w.id || itemIdOf(w.url ?? "")).filter(Boolean);
  for (let i = 0; i < ids.length; i += 50) {
    const data = await gql(token, `query($ids:[ID!]) { items(ids:$ids) { ${ITEM_FIELDS} } }`, { ids: ids.slice(i, i + 50) });
    items.push(...(data.items ?? []).map((r: any) => apiItem(r, L)));
  }
  let me = user;
  if (discoverBoard) {
    const boardId = boardIdOf(discoverBoard);
    if (!boardId) throw new Error(`cannot find a board id in ${discoverBoard}`);
    const fields = `cursor items { ${ITEM_FIELDS} }`;
    const first = await gql(token, `query($b:[ID!]) { me { name } boards(ids:$b) { items_page(limit:100) { ${fields} } } }`, { b: [boardId] });
    me = me || first.me?.name || "";
    let page = first.boards?.[0]?.items_page;
    const raw: any[] = [...(page?.items ?? [])];
    let cursor: string | null = page?.cursor ?? null;
    while (cursor) {
      const next = await gql(token, `query($c:String!) { next_items_page(limit:100, cursor:$c) { ${fields} } }`, { c: cursor });
      raw.push(...next.next_items_page.items);
      cursor = next.next_items_page.cursor;
    }
    const isMe = me ? userMatcher(me) : null;
    for (const r of raw) {
      const it = apiItem(r, L);
      const hay = L.match_user_in.map((f) => it.fields[f]).filter(Boolean);
      const people = (r.column_values ?? []).filter((c: any) => c.type === "people").map((c: any) => String(c.text ?? ""));
      if (isMe && !(hay.length ? hay : people).some((h: string) => isMe.test(h))) continue;
      if (!items.some((i) => i.id === it.id)) items.push(it);
    }
  }
  return { items, user: me };
}

// ---------------------------------------------------------------- browser strategy (read-only)

async function openBrowser(cfg: Config, cfgDir: string, firstUrl: string): Promise<{ page: Page; close: () => Promise<void> }> {
  const b = cfg.browser ?? {};
  if (b.mode === "cdp") {
    const cdp = b.cdp_url ?? "http://127.0.0.1:9222";
    log(`attaching to your running browser at ${cdp}`);
    const browser: Browser = await chromium.connectOverCDP(cdp);
    const ctx = browser.contexts()[0] ?? (await browser.newContext());
    // use our own tab so the one you are looking at is left alone
    const page = await ctx.newPage();
    return {
      page,
      close: async () => {
        await page.close().catch(() => {});
        await browser.close().catch(() => {}); // only drops the CDP connection
      },
    };
  }
  const profile = resolve(cfgDir, b.profile_dir ?? "browser-profile");
  mkdirSync(profile, { recursive: true });
  log(`launching browser (profile: ${profile})`);
  const ctx: BrowserContext = await chromium.launchPersistentContext(profile, {
    headless: b.headless ?? false,
    channel: b.channel || undefined,
    viewport: { width: 1600, height: 1000 },
  });
  const page = ctx.pages()[0] ?? (await ctx.newPage());
  await page.goto(firstUrl, { waitUntil: "domcontentloaded" });
  if (/login|auth/.test(page.url()) || !/monday\.com\/(boards|workspaces)/.test(page.url())) {
    const secs = b.login_timeout_sec ?? 300;
    log(`log in to Monday in the opened window (waiting up to ${secs}s)...`);
    await page.waitForURL(/monday\.com\/boards\//, { timeout: secs * 1000 });
  }
  return { page, close: () => ctx.close() };
}

// On a cold load the title renders first, then the updates list briefly shows its empty state
// ("no updates yet"), then skeletons, then the posts. Poll until the list stops changing: posts
// that hold for 1s, or no posts and no skeleton that hold for 3s (an item with no updates).
async function waitForUpdatesToSettle(page: Page, sel: Selectors): Promise<void> {
  const deadline = Date.now() + 25_000;
  let last = "";
  let since = Date.now();
  while (Date.now() < deadline) {
    const s = await page
      .evaluate(
        (sel) => ({
          list: !!document.querySelector(sel.updatesList),
          skel: document.querySelectorAll(sel.updatesLoading).length,
          posts: document.querySelectorAll(sel.update).length,
        }),
        sel,
      )
      .catch(() => ({ list: false, skel: 0, posts: 0 }));
    const sig = JSON.stringify(s);
    if (sig !== last) {
      last = sig;
      since = Date.now();
    }
    const stable = Date.now() - since;
    if (s.list && !s.skel && ((s.posts > 0 && stable >= 1000) || (s.posts === 0 && stable >= 3000))) return;
    await page.waitForTimeout(250);
  }
  log("updates list did not settle; updates may be missing");
}

async function readItemPage(page: Page, url: string, L: Layout): Promise<Item> {
  const sel = L.selectors;
  await page.goto(url, { waitUntil: "domcontentloaded" });
  await page.waitForSelector(`${sel.update}, ${sel.description}, ${sel.itemTitle}`, { timeout: 30_000 }).catch(() => {});
  await waitForUpdatesToSettle(page, sel);
  const data = await inPage(
    page,
    ({ L, itemId }: { L: Layout; itemId: string }) => {
      const sel = L.selectors;
      const txt = (el: Element | null | undefined) => (el?.textContent ?? "").replace(/\s+/g, " ").trim();
      // multi-line text as shown (keeps paragraphs, code blocks, CSV rows), without the
      // "... see more" expander: long posts are only clamped by CSS, the full text is in the DOM
      const rich = (el: Element | null | undefined): string => {
        if (!el) return "";
        let t = (el as HTMLElement).innerText ?? el.textContent ?? "";
        for (const x of Array.from(el.querySelectorAll(sel.updateExpander))) {
          const xt = ((x as HTMLElement).innerText ?? "").trim();
          if (xt && t.trimEnd().endsWith(xt)) t = t.trimEnd().slice(0, -xt.length);
        }
        return t.replace(/\u00a0/g, " ").replace(/[ \t]+\n/g, "\n").replace(/\n{3,}/g, "\n\n").trim();
      };
      // try a selector list in the order written (querySelector would take document order)
      const first = (root: ParentNode, list: string): Element | null => {
        for (const s of list.split(",")) {
          const el = s.trim() ? root.querySelector(s) : null;
          if (el && txt(el)) return el;
        }
        return null;
      };
      const updates = Array.from(document.querySelectorAll(sel.update))
        .filter((el) => !el.parentElement?.closest(sel.update))
        .map((el, i) => {
          const time = first(el, sel.updateTime);
          const authorEl = first(el, sel.updateAuthor);
          // Monday puts the post id on the author element: data-testid="text_post-author-<id>"
          const postId = authorEl?.getAttribute("data-testid")?.match(/post-author-(\d+)/)?.[1];
          return {
            id: el.getAttribute("data-post-id") || el.getAttribute("data-update-id") || postId || el.id || String(i),
            author: txt(authorEl),
            created_at: time?.getAttribute("datetime") || time?.getAttribute("title") || time?.getAttribute("aria-label") || txt(time),
            text: rich(first(el, sel.updateBody)) || rich(el),
          };
        })
        .filter((u) => u.text);
      // The item page is a panel over the board; its columns are only on the board row.
      const row = itemId ? document.querySelector(`[data-testid='item-${itemId}']`) : null;
      const fields = row ? readRow(row, L).fields : {};
      return {
        name: txt(first(document, sel.itemTitle)),
        description: rich(first(document, sel.description)),
        board: txt(first(document, sel.boardName)),
        fields,
        updates,
      };
    },
    { L, itemId: itemIdOf(url) },
  );
  return { id: itemIdOf(url), url, status: "", priority: "", ...data };
}

/** item URL -> row fields, for the rows assigned to `user` (every row when user is empty) */
async function discoverOnBoard(page: Page, boardUrl: string, user: string, L: Layout): Promise<Map<string, Record<string, string>>> {
  const sel = L.selectors;
  await page.goto(boardUrl, { waitUntil: "domcontentloaded" });
  await page.waitForSelector(sel.row, { timeout: 60_000 }).catch(() => log("no board rows matched selectors.row"));
  await page.waitForTimeout(1500);
  const base = boardUrl.split("?")[0].replace(/\/views\/.*$/, "").replace(/\/pulses\/.*$/, "");
  const found = new Map<string, Record<string, string>>();
  let stale = 0;
  // the board is virtualized: scroll and collect until nothing new shows up
  for (let step = 0; step < 300 && stale < 4; step++) {
    const rows = await inPage(
      page,
      ({ L, user }: { L: Layout; user: string }) => {
        const sel = L.selectors;
        const esc = user.trim().replace(/[.*+?^${}()|[\]\\]/g, "\\$&").replace(/\s+/g, "\\s+");
        const isMe = user ? new RegExp(`(^|[^\\p{L}\\p{N}])${esc}($|[^\\p{L}\\p{N}])`, "iu") : null;
        const out: { id: string; fields: Record<string, string> }[] = [];
        for (const row of Array.from(document.querySelectorAll(sel.row))) {
          if (row.parentElement?.closest(sel.row)) continue;
          const r = readRow(row, L);
          // look for the user in the configured fields; without them, in every cell value
          // (the item name is already cut out of the values, so a title can't match)
          const hay = L.match_user_in.map((f) => r.fields[f]).filter(Boolean);
          const configured = L.match_user_in.some((f) => f in r.fields) || hay.length > 0;
          if (isMe && !(configured ? hay : r.cells).some((h) => isMe.test(h))) continue;
          const link = row.querySelector("a[href*='/pulses/']") as HTMLAnchorElement | null;
          const id =
            row.getAttribute("data-pulse-id") ||
            row.getAttribute("data-item-id") ||
            row.getAttribute("data-testid")?.match(/^item-(\d+)$/)?.[1] ||
            link?.href.match(/\/pulses\/(\d+)/)?.[1];
          if (id) out.push({ id, fields: r.fields });
        }
        return out;
      },
      { L, user },
    );
    const before = found.size;
    for (const r of rows) found.set(`${base}/pulses/${r.id}`, r.fields);
    stale = found.size === before ? stale + 1 : 0;
    await page.evaluate((s) => {
      const el =
        (Array.from(document.querySelectorAll(s)) as HTMLElement[]).find((c) => c.scrollHeight > c.clientHeight + 10) ??
        (document.scrollingElement as HTMLElement);
      el.scrollTop += el.clientHeight * 0.8;
    }, sel.scroller);
    await page.waitForTimeout(350);
  }
  log(`found ${found.size} item(s) for "${user || "everyone"}" on the board`);
  return found;
}

async function viaBrowser(cfg: Config, cfgDir: string, wanted: Wanted[], discoverBoard: string, user: string, debugDir: string, L: Layout): Promise<Item[]> {
  const urls = wanted.map((w) => w.url).filter((u): u is string => !!u);
  const missing = wanted.filter((w) => !w.url && w.id);
  if (missing.length) log(`skipping ${missing.length} item(s) linked by id only: link them with the full item URL for browser scraping`);
  const first = urls[0] ?? discoverBoard;
  if (!first) return [];
  const { page, close } = await openBrowser(cfg, cfgDir, first);
  try {
    let rowFields = new Map<string, Record<string, string>>();
    if (discoverBoard) {
      rowFields = await discoverOnBoard(page, discoverBoard, user, L);
      for (const u of rowFields.keys()) if (!urls.includes(u)) urls.push(u);
    }
    const items: Item[] = [];
    for (const [i, url] of urls.entries()) {
      log(`reading item ${i + 1}/${urls.length}: ${url}`);
      const item = await readItemPage(page, url, L);
      item.fields = { ...(rowFields.get(url) ?? {}), ...item.fields };
      item.status = item.fields.status ?? "";
      item.priority = item.fields.priority ?? "";
      items.push(item);
      if (debugDir && i === 0) {
        mkdirSync(debugDir, { recursive: true });
        writeFileSync(resolve(debugDir, "item.html"), await page.content());
        await page.screenshot({ path: resolve(debugDir, "item.png") });
        log(`debug: wrote item.html / item.png to ${debugDir}`);
      }
    }
    return items;
  } finally {
    await close();
  }
}

// ---------------------------------------------------------------- main

async function main(): Promise<void> {
  const args = parseArgs(process.argv.slice(2));
  const cfgPath = resolve(String(args.config ?? "../config.json"));
  const outPath = resolve(String(args.out ?? "../snapshots/latest.json"));
  const cfgDir = dirname(cfgPath);
  const cfg: Config = existsSync(cfgPath) ? JSON.parse(readFileSync(cfgPath, "utf8")) : {};
  const layout = loadLayout(cfg);
  const wanted: Wanted[] = typeof args.items === "string" && existsSync(args.items) ? JSON.parse(readFileSync(args.items, "utf8")) : [];
  const discoverBoard = args.discover ? String(typeof args.url === "string" ? args.url : cfg.board_url ?? "") : "";
  if (args.discover && !discoverBoard) throw new Error("--discover needs a board: set board_url (ztask init --board <url>) or pass --url");
  let user = cfg.user ?? "";
  const debugDir = args.debug ? resolve(dirname(outPath), "debug") : "";

  const token = process.env[cfg.api?.token_env ?? "MONDAY_API_TOKEN"];
  let items: Item[];
  let source: "api" | "browser";
  if (token) {
    log("using the Monday API (read-only queries)");
    ({ items, user } = await viaApi(token, wanted, discoverBoard, user, layout));
    source = "api";
  } else {
    if (discoverBoard && !user) log('warning: config.user is empty; every board item will be returned (ztask init --user "Your Name")');
    items = await viaBrowser(cfg, cfgDir, wanted, discoverBoard, user, debugDir, layout);
    source = "browser";
  }
  mkdirSync(dirname(outPath), { recursive: true });
  writeFileSync(outPath, JSON.stringify({ source, user, scraped_at: new Date().toISOString(), items }, null, 2));
  log(`${items.length} item(s) written to ${outPath}`);
}

main().catch((err) => {
  log(`error: ${err instanceof Error ? err.message : String(err)}`);
  process.exit(1);
});
