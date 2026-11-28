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
// Strategies:
//   1. Monday GraphQL API (read queries only) when $MONDAY_API_TOKEN (config.api.token_env) is set.
//   2. Playwright reading the pages:
//      - browser.mode = "cdp": attach to YOUR running Chrome/Edge started with
//        --remote-debugging-port=9222 and reuse its Monday session.
//      - browser.mode = "persistent" (default): a real browser window with a profile kept in
//        .ztask/browser-profile; log in once and it is remembered.
//
// Output JSON (--out): { source, user, scraped_at, items: [{ id, name, url, board, status, description, updates: [{id, author, created_at, text}] }] }
// Progress messages go to stderr.

import { chromium } from "playwright";
import type { Browser, BrowserContext, Page } from "playwright";
import { readFileSync, writeFileSync, mkdirSync, existsSync } from "node:fs";
import { dirname, resolve } from "node:path";

interface Selectors {
  row: string;
  rowName: string;
  update: string;
  updateAuthor: string;
  updateTime: string;
  updateBody: string;
  description: string;
  itemTitle: string;
  itemStatus: string;
  scroller: string;
}

interface Config {
  board_url?: string;
  user?: string;
  browser?: {
    mode?: "cdp" | "persistent";
    cdp_url?: string;
    channel?: string;
    profile_dir?: string;
    headless?: boolean;
    login_timeout_sec?: number;
  };
  api?: { token_env?: string };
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
  description: string;
  updates: Update[];
}

interface Wanted {
  task?: string;
  id?: string;
  url?: string;
}

// Best-effort defaults; Monday's DOM changes over time. If something comes back empty, run
// `ztask scrape --debug` and override these in .ztask/config.json -> "selectors".
const DEFAULT_SELECTORS: Selectors = {
  row: "[data-testid='pulse-row'], .pulse-component-wrapper, .pulse-component, [role='row'][data-item-id]",
  rowName: "[data-testid='name-cell'] [class*='text'], .name-cell-text, .pulse-name-text, [class*='name-cell'] [class*='text']",
  update: "[data-testid='update-component'], .post-component, [class*='PostComponent'], [class*='update-component'], [class*='UpdateComponent']",
  updateAuthor: "[class*='post-header'] [class*='name'], [class*='author'], [class*='creator'], [class*='UserName']",
  updateTime: "time, [class*='post-time'], [class*='time-stamp'], [class*='timestamp'], [class*='TimeAgo']",
  updateBody: "[class*='post-body'], [class*='update-body'], [class*='UpdateBody'], [class*='body-text'], .ql-editor",
  description: "[data-testid='item-description'], [class*='item-description'], [class*='ItemDescription'], [class*='pulse-description']",
  itemTitle: "[data-testid='item-name'], [class*='pulse-page-header'] [class*='name'], [class*='ItemName'], [class*='item-name']",
  itemStatus: "[class*='status-cell'], [class*='StatusCell'], [data-testid='status-cell']",
  scroller: ".board-content, [class*='board-content'], [class*='BoardContent'], [class*='scrollable']",
};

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

function apiItem(r: any): Item {
  const cols: any[] = r.column_values ?? [];
  const status = cols.find((c) => c.type === "status")?.text ?? "";
  const longText =
    cols.find((c) => c.type === "long_text" && /descri/i.test(c.column?.title ?? "")) ?? cols.find((c) => c.type === "long_text");
  return {
    id: String(r.id),
    name: r.name ?? "",
    url: r.url ?? "",
    board: r.board?.name ?? "",
    status,
    description: longText?.text ?? "",
    updates: (r.updates ?? []).map((u: any) => ({
      id: String(u.id),
      author: u.creator?.name ?? "",
      created_at: u.created_at ?? "",
      text: (u.text_body ?? "").trim(),
    })),
  };
}

async function viaApi(token: string, wanted: Wanted[], discoverBoard: string, user: string): Promise<{ items: Item[]; user: string }> {
  const items: Item[] = [];
  const ids = wanted.map((w) => w.id || itemIdOf(w.url ?? "")).filter(Boolean);
  for (let i = 0; i < ids.length; i += 50) {
    const data = await gql(token, `query($ids:[ID!]) { items(ids:$ids) { ${ITEM_FIELDS} } }`, { ids: ids.slice(i, i + 50) });
    items.push(...(data.items ?? []).map(apiItem));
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
    const mine = raw.filter((r) =>
      (r.column_values ?? []).some((c: any) => c.type === "people" && me && String(c.text ?? "").toLowerCase().includes(me.toLowerCase())),
    );
    for (const r of mine) if (!items.some((i) => i.id === String(r.id))) items.push(apiItem(r));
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

async function readItemPage(page: Page, url: string, sel: Selectors): Promise<Item> {
  await page.goto(url, { waitUntil: "domcontentloaded" });
  await page.waitForSelector(`${sel.update}, ${sel.description}, ${sel.itemTitle}`, { timeout: 30_000 }).catch(() => {});
  await page.waitForTimeout(1500);
  const data = await page.evaluate((sel) => {
    const txt = (el: Element | null | undefined) => (el?.textContent ?? "").replace(/\s+/g, " ").trim();
    const updates = Array.from(document.querySelectorAll(sel.update))
      .filter((el) => !el.parentElement?.closest(sel.update))
      .map((el, i) => {
        const time = el.querySelector(sel.updateTime);
        return {
          id: el.getAttribute("data-post-id") || el.getAttribute("data-update-id") || el.id || String(i),
          author: txt(el.querySelector(sel.updateAuthor)),
          created_at: time?.getAttribute("datetime") || time?.getAttribute("title") || txt(time),
          text: txt(el.querySelector(sel.updateBody)) || txt(el),
        };
      })
      .filter((u) => u.text);
    return {
      name: txt(document.querySelector(sel.itemTitle)),
      description: txt(document.querySelector(sel.description)),
      status: txt(document.querySelector(sel.itemStatus)),
      board: txt(document.querySelector("[data-testid='board-name'], .board-name, [class*='BoardName']")),
      updates,
    };
  }, sel);
  return { id: itemIdOf(url), url, ...data };
}

async function discoverOnBoard(page: Page, boardUrl: string, user: string, sel: Selectors): Promise<string[]> {
  await page.goto(boardUrl, { waitUntil: "domcontentloaded" });
  await page.waitForSelector(sel.row, { timeout: 60_000 }).catch(() => log("no board rows matched selectors.row"));
  await page.waitForTimeout(1500);
  const urls = new Set<string>();
  let stale = 0;
  // the board is virtualized: scroll and collect until nothing new shows up
  for (let step = 0; step < 300 && stale < 4; step++) {
    const found: string[] = await page.evaluate(
      ({ sel, user }) => {
        const out: string[] = [];
        for (const row of Array.from(document.querySelectorAll(sel.row))) {
          if (row.parentElement?.closest(sel.row)) continue;
          const who = Array.from(row.querySelectorAll("img[alt], [title], [aria-label]"))
            .map((e) => e.getAttribute("alt") || e.getAttribute("title") || e.getAttribute("aria-label") || "")
            .join(" | ")
            .toLowerCase();
          if (user && !who.includes(user.toLowerCase())) continue;
          const link = row.querySelector("a[href*='/pulses/']") as HTMLAnchorElement | null;
          const id = row.getAttribute("data-pulse-id") || row.getAttribute("data-item-id") || link?.href.match(/\/pulses\/(\d+)/)?.[1];
          if (id) out.push(id);
        }
        return out;
      },
      { sel, user },
    );
    const before = urls.size;
    for (const id of found) urls.add(`${boardUrl.split("?")[0].replace(/\/views\/.*$/, "")}/pulses/${id}`);
    stale = urls.size === before ? stale + 1 : 0;
    await page.evaluate((s) => {
      const el =
        (Array.from(document.querySelectorAll(s)) as HTMLElement[]).find((c) => c.scrollHeight > c.clientHeight + 10) ??
        (document.scrollingElement as HTMLElement);
      el.scrollTop += el.clientHeight * 0.8;
    }, sel.scroller);
    await page.waitForTimeout(350);
  }
  log(`found ${urls.size} item(s) for "${user || "everyone"}" on the board`);
  return [...urls];
}

async function viaBrowser(cfg: Config, cfgDir: string, wanted: Wanted[], discoverBoard: string, user: string, debugDir: string): Promise<Item[]> {
  const sel: Selectors = { ...DEFAULT_SELECTORS, ...(cfg.selectors ?? {}) };
  const urls = wanted.map((w) => w.url).filter((u): u is string => !!u);
  const missing = wanted.filter((w) => !w.url && w.id);
  if (missing.length) log(`skipping ${missing.length} item(s) linked by id only: link them with the full item URL for browser scraping`);
  const first = urls[0] ?? discoverBoard;
  if (!first) return [];
  const { page, close } = await openBrowser(cfg, cfgDir, first);
  try {
    if (discoverBoard) for (const u of await discoverOnBoard(page, discoverBoard, user, sel)) if (!urls.includes(u)) urls.push(u);
    const items: Item[] = [];
    for (const [i, url] of urls.entries()) {
      log(`reading item ${i + 1}/${urls.length}: ${url}`);
      const item = await readItemPage(page, url, sel);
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
    ({ items, user } = await viaApi(token, wanted, discoverBoard, user));
    source = "api";
  } else {
    if (discoverBoard && !user) log('warning: config.user is empty; every board item will be returned (ztask init --user "Your Name")');
    items = await viaBrowser(cfg, cfgDir, wanted, discoverBoard, user, debugDir);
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
