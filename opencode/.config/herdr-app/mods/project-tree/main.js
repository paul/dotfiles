// Project tree: machine → project → space → tab. A project is a git repo with all
// of its worktrees (its common git dir); spaces outside git sit under their machine.
// Each space shows its ticket (get-ticket, run on the space's machine) and its PR.

import { View, div, svg, image } from "gpui-kit";
import { v_flex, h_flex } from "gpui-base";
import { spaces, machines, panes, agents, run, openOverlay, exec, hc, theme, shared, setShared, watchFolder, window, layout, setAgentOrder } from "herdr";

function find(node, id) {
  if (node?.id === id) return node;
  for (const child of node?.children ?? []) {
    const found = find(child, id);
    if (found) return found;
  }
  return null;
}

// The sidebar's rail goes by its width, not a flag: dragging its edge narrows it too.
const narrow = () => (find(layout(), "sidebar")?.size?.px ?? Infinity) < 160;

// Where a space is now: its first terminal's live folder, else where it was made.
// `ps`: panes(), read once by the caller (each read copies every pane).
function place(s, ps) {
  const tabs = new Set((s.tabs ?? []).map((c) => c.id));
  return ps.find((p) => tabs.has(p.tab) && p.cwd)?.cwd || s.folder;
}
const RAIL_CELL = 32;
const railCell = (el) => h_flex().flex_none().justify_center().child(el);
const where = (s, ps) => JSON.stringify([s.machine ?? null, place(s, ps)]);
const base = (path) => path.replace(/\/+$/, "").split("/").pop();
const ICON = (name) => `mods/workspace-chrome/${name}.svg`;
// Changes made outside Herdr (an editor's save, a commit in another app): looked
// for this often, in repos the list shows, while the window is in front.
const FALLBACK = 60000;
const PR_EVERY = 5 * 60000;
const DEFAULT_BRANCHES = new Set(["main", "master"]);
const RANK = { blocked: 4, done: 3, working: 2, idle: 1 };
const urgent = (list) => list.reduce((a, s) => ((RANK[s] ?? 0) > (RANK[a] ?? 0) ? s : a), null);

// What a stored color name looks like on an avatar (the same in every mod
// that draws space avatars): one strong color per hue, light and dark alike.
const MARK = { ansi6: "#22a99a", ansi3: "#e3814f", ansi4: "#5b8def", ansi5: "#8b7cf6", ansi2: "#3fae6a", ansi1: "#d9649a" };
const PALETTE = ["ansi6", "ansi3", "ansi4", "ansi5", "ansi2", "ansi1"];
const hue = (name) => MARK[PALETTE[[...name].reduce((h, c) => (h * 31 + c.charCodeAt(0)) >>> 0, 7) % PALETTE.length]];

export function glyph(status) {
  return status === "blocked" || status === "done" ? "●" : "·";
}

export function tone(t, status) {
  return t[status] ?? t.unknown;
}

const openUrl = (url) => exec("open", [url]).catch(() => {});
const WORKTREES_EVERY = 60000;
// The session title from opencode's terminal title, not its OSC 7501 report: an idle report
// has no title, so a rename between turns would never arrive.
const OPENCODE = /^OC \| (.+)$/;
// What opencode calls a session until it has generated a title.
const UNTITLED = /^(New|Child) session - \d{4}-\d\d-\d\dT/;
const sessionTitle = (p) => {
  const title = p.title?.match(OPENCODE)?.[1];
  return title && !UNTITLED.test(title) ? title : null;
};
const SHORTEN = `Turn this issue title into a 2-4 word label for a sidebar. Keep domain words; drop filler like "update", "bring", "current patterns". Reply with only the label: no quotes, no trailing period.\n\n`;

// A 2-4 word label for a ticket title, or null when it can't give one. Runs in the
// project's folder so opencode uses that project's model; the session it makes is deleted.
async function shorten(title, on, cwd) {
  let text = "", session = null;
  try {
    const r = await exec("opencode", ["run", "--format", "json", "--title", "herdr label", SHORTEN + title], { cwd, on, timeout: 60000 });
    for (const line of r.stdout.split("\n")) {
      try {
        const e = JSON.parse(line);
        session ??= e.sessionID ?? null;
        if (e.type === "text" && e.part?.text) text = e.part.text;
      } catch {}
    }
  } catch {}
  if (session) exec("opencode", ["session", "delete", session], { cwd, on }).catch(() => {});
  const label = text.trim().split("\n").pop().trim().replace(/^["'`]+|["'`.]+$/g, "");
  const words = label.split(/\s+/).filter(Boolean).length;
  return words >= 1 && words <= 5 && label.length <= 40 ? label : null;
}

// `git worktree list --porcelain` as [{ path, branch }], bare entries left out.
function parseWorktrees(text) {
  const out = [];
  for (const block of text.split(/\n\n+/)) {
    const lines = block.split("\n");
    const path = lines.find((l) => l.startsWith("worktree "))?.slice(9);
    if (!path || lines.includes("bare")) continue;
    const branch = lines.find((l) => l.startsWith("branch "))?.slice(7).replace(/^refs\/heads\//, "") ?? null;
    out.push({ path, branch });
  }
  return out;
}

export default class ProjectTree extends View {
  init(_props, cx) {
    this.git = {}; // where() -> { name, branch, repo, linked }, null: not a repo
    this.checked = {}; // where() -> when it was last looked at
    this.unsure = new Set(); // where()s git couldn't answer for (a machine away)
    this.pending = new Set(); // where()s to look at next
    this.busy = {}; // pane -> an agent working or a program in front of its shell
    this.ready = {}; // machine -> its layout was readable at the last look
    this.at = {}; // space -> its where() at the last look
    this.watching = new Set(); // local repos' git folders
    this.prs = {}; // [repo, branch] -> { pr, at }
    this.prPending = new Map(); // [repo, branch] -> [machine, folder] to ask gh in
    this.worktrees = {}; // repo -> { list: [{ path, branch }], at }
    // Lookup -> get-ticket's answer, kept once found. Not found is remembered for this run
    // only, so a tracker set up later is asked on the next start.
    this.lookups = JSON.parse(localStorage.getItem("lookups") ?? "{}");
    this.shorts = JSON.parse(localStorage.getItem("shorts") ?? "{}"); // title -> short label
    // Space -> the ticket id found for it, still asked for after a rename drops it from the name.
    this.spaceTickets = JSON.parse(localStorage.getItem("space.tickets") ?? "{}");
    // Space or tab -> the name this mod gave it. Herdr marks every rename `named`, so a
    // name that differs from this one was typed by someone, and stays.
    this.titled = JSON.parse(localStorage.getItem("titled") ?? "{}");
    this.ticketQueue = [];
    // Spaces made while this runs wait (at most a moment) for their git, so a
    // worktree appears under its project instead of jumping there.
    this.shown = new Set(spaces().map((s) => s.id));
    this.born = {};
    this.drag = null; // { kind, id, group, over }
    this.topItems = {}; // "top:<machine>" -> the items last drawn there
    this.machines = [];
    this.reconnecting = JSON.parse(localStorage.getItem("machines.reconnecting") ?? "{}");
    for (const state of Object.values(this.reconnecting)) state.busy = false;
    this.folded = new Set(JSON.parse(localStorage.getItem("machines.folded") ?? "[]"));
    this.treeFolded = new Set(JSON.parse(localStorage.getItem("tree.folded") ?? "[]"));
    this.refreshMachines(cx);
    cx.timer.every(15000, cx => this.refreshMachines(cx));
    // `git status` walks the whole tree, on another machine a process there:
    // only when its answer could have changed (see `due`).
    cx.timer.every(250, (cx) => this.checkNew(cx));
  }

  checkNew(cx) {
    const now = Date.now();
    const sp = spaces();
    const ps = panes();
    for (const s of sp) if (!this.shown.has(s.id)) this.born[s.id] ??= now;
    const due = this.due(now, sp, ps);
    if (due.size) this.refreshGit(due, cx);
    const prs = this.duePrs(now, sp, ps);
    if (prs.length) this.refreshPrs(prs, cx);
    this.wantTickets(sp, ps, cx);
    this.autoTitle(sp, ps);
    const waiting = sp.some((s) => !this.shown.has(s.id));
    this.publishFolders(this.tree());
    if (waiting) cx.notify();
  }

  // Where a space's new tabs start (project-tabs opens them): the checkout of its
  // branch, else the project's main checkout. Published from the timer, which keeps
  // running while the sidebar is hidden.
  publishFolders(tree) {
    const out = {};
    for (const host of tree.values()) for (const p of host.projects) {
      const list = this.worktrees[p.repo]?.list ?? [];
      const main = list.find((x) => DEFAULT_BRANCHES.has(x.branch))?.path ?? JSON.parse(p.repo)[1].replace(/\/\.git$/, "");
      for (const r of p.rows) out[r.w.id] = list.find((x) => x.branch && x.branch === r.branch)?.path ?? main;
    }
    if (JSON.stringify(out) !== JSON.stringify(shared("space.folder") ?? {})) setShared("space.folder", out);
  }

  // A tab takes its opencode session's title, a space its first tab's while that tab's name
  // is automatic: naming the first tab by hand says the space is about more.
  // Only names nobody typed change; space-start's bare ticket id counts as nobody's.
  autoTitle(sp, ps) {
    let changed = false;
    const give = (kind, x, title, ours) => {
      if (x.named && !ours && x.name !== this.titled[x.id]) return false;
      if (title && x.name !== title) {
        run(`${kind}.rename`, { id: x.id, name: title });
        this.titled[x.id] = title;
        changed = true;
      }
      return true;
    };
    for (const w of sp) {
      const first = w.tabs?.[0];
      if (!first) continue;
      const titleOf = (c) => ps.filter((p) => p.tab === c.id).map(sessionTitle).find(Boolean);
      for (const c of w.tabs.slice(1)) give("tab", c, titleOf(c), false);
      const title = titleOf(first);
      if (give("tab", first, title, false)) give("space", w, title, w.name.toLowerCase() === this.spaceTickets[w.id]?.toLowerCase());
    }
    if (changed) localStorage.setItem("titled", JSON.stringify(this.titled));
  }

  // Places whose git could have changed: new ones (a new space, a cd), where a
  // command or an agent's turn just ended (a checkout, a commit, edits), those on
  // a machine that is back, and repos in view whose fallback is due.
  due(now, sp, ps) {
    const at = {};
    for (const s of sp) at[s.id] = where(s, ps);
    const keys = new Set(Object.values(at).filter((k) => JSON.parse(k)[1]));
    const due = new Set([...keys].filter((k) => !(k in this.git)));
    for (const [id, k] of Object.entries(at)) if (this.at[id] && this.at[id] !== k && keys.has(k)) due.add(k);
    this.at = at;
    const spaceOf = {};
    for (const s of sp) for (const t of s.tabs ?? []) spaceOf[t.id] = s;
    const busy = {};
    for (const p of ps) {
      if (!p.terminal || !spaceOf[p.tab]) continue;
      busy[p.pane] = p.status === "working" || !(p.program?.shell || p.program?.agent);
      if (this.busy[p.pane] && !busy[p.pane]) due.add(at[spaceOf[p.tab].id]);
    }
    this.busy = busy;
    for (const m of machines()) {
      const ready = m.layout === "ready";
      if (ready && this.ready[m.name] === false) for (const k of keys) if (JSON.parse(k)[0] === m.name) due.add(k);
      this.ready[m.name] = ready;
    }
    if (window().active) {
      for (const k of keys) {
        const asks = this.git[k] || this.unsure.has(k);
        if (asks && !this.folded.has(JSON.parse(k)[0]) && now - (this.checked[k] ?? 0) > FALLBACK) due.add(k);
      }
    }
    return due;
  }


  // The branch a space works on: a pane of it off the default branch, else the repo's
  // worktree whose branch names the space's ticket (an agent made it with `wt switch`
  // without moving its own folder), else where its first terminal is.
  work(w, ps, g, id) {
    const tabs = new Set((w.tabs ?? []).map((c) => c.id));
    const pane = ps.find((p) => tabs.has(p.tab) && p.cwd && p.branch && !DEFAULT_BRANCHES.has(p.branch));
    if (pane) return { branch: pane.branch, cwd: pane.cwd };
    const wt = id && (this.worktrees[g.repo]?.list ?? []).find((x) => x.branch?.toLowerCase().includes(id.toLowerCase()));
    if (wt) return { branch: wt.branch, cwd: wt.path };
    return { branch: g.branch, cwd: place(w, ps) };
  }

  // A repo space's ticket and the branch it works on. The lookup asks with the space's
  // name and branch before the ticket's worktree is known, so the key stays the same
  // after an agent makes that worktree.
  resolve(w, ps, g) {
    const start = this.work(w, ps, g, null);
    const name = w.named ? w.name : null;
    const texts = this.queryTexts(name, start.branch, this.spaceTickets[w.id]);
    const key = JSON.stringify([w.machine ?? null, g.repo, ...texts]);
    const ticket = texts.length ? this.lookups[key] ?? null : null;
    return { ...this.work(w, ps, g, ticket?.id), ticket, texts, key, cwd0: start.cwd, name, branch0: start.branch };
  }

  // What get-ticket searches, first match wins: a ticket named in the space name beats the
  // one found before, so renaming a space to another ticket id switches to it.
  queryTexts(name, branch, known) {
    return [...new Set([name, DEFAULT_BRANCHES.has(branch) ? null : branch, known].filter(Boolean))];
  }

  // Branches off the default one whose PR wasn't asked for yet, or not for a while.
  duePrs(now, sp, ps) {
    const out = [];
    for (const s of sp) {
      const g = this.git[where(s, ps)];
      if (!g) continue;
      const wk = this.resolve(s, ps, g);
      if (!wk.branch || DEFAULT_BRANCHES.has(wk.branch)) continue;
      const key = JSON.stringify([g.repo, wk.branch]);
      if (this.prPending.has(key)) continue;
      const seen = this.prs[key];
      if (!seen || (window().active && now - seen.at > PR_EVERY)) out.push([key, JSON.stringify([s.machine ?? null, wk.cwd])]);
    }
    return out;
  }

  // Spaces whose lookup wasn't asked yet: get-ticket on the space's machine, in its repo.
  wantTickets(sp, ps, cx) {
    for (const w of sp) {
      const g = this.git[where(w, ps)];
      if (!g) continue;
      const { texts, key, cwd0, name, branch0 } = this.resolve(w, ps, g);
      const found = this.lookups[key];
      if (found && this.spaceTickets[w.id] !== found.id) {
        this.spaceTickets[w.id] = found.id;
        localStorage.setItem("space.tickets", JSON.stringify(this.spaceTickets));
        this.lookups[JSON.stringify([w.machine ?? null, g.repo, ...this.queryTexts(name, branch0, found.id)])] = found;
      }
      if (!texts.length || key in this.lookups) continue;
      this.lookups[key] = undefined;
      this.ticketQueue.push({ key, on: w.machine ?? null, cwd: cwd0, texts, space: w.id, repo: g.repo, name, branch: branch0 });
    }
    if (!this.ticketQueue.length || this.fetchingTickets) return;
    this.fetchingTickets = true;
    cx.spawn(async (cx) => {
      while (this.ticketQueue.length) {
        const { key, on, cwd, texts, space, repo, name, branch } = this.ticketQueue.shift();
        let ticket = null;
        try {
          const r = await exec("get-ticket", ["-C", cwd, ...texts], { on, timeout: 30000 });
          if (r.code === 0) ticket = JSON.parse(r.stdout);
        } catch {}
        if (ticket?.title) {
          ticket.short = this.shorts[ticket.title] ??= await shorten(ticket.title, on, cwd);
          if (!ticket.short) delete this.shorts[ticket.title];
          localStorage.setItem("shorts", JSON.stringify(this.shorts));
        }
        this.lookups[key] = ticket;
        if (ticket) {
          this.spaceTickets[space] = ticket.id;
          localStorage.setItem("space.tickets", JSON.stringify(this.spaceTickets));
          // The next look includes the found id: answer it now instead of asking again.
          this.lookups[JSON.stringify([on, repo, ...this.queryTexts(name, branch, ticket.id)])] = ticket;
        }
        localStorage.setItem("lookups", JSON.stringify(Object.fromEntries(Object.entries(this.lookups).filter(([, v]) => v?.short))));
        cx.notify();
      }
      this.fetchingTickets = false;
    });
  }

  // A repo's checkouts, at most once a minute (one is made by `wt switch` outside Herdr).
  async listWorktrees(repo, cwd, on) {
    const seen = this.worktrees[repo];
    if (seen && Date.now() - seen.at < WORKTREES_EVERY) return seen.list;
    const entry = this.worktrees[repo] = { list: seen?.list ?? [], at: Date.now() };
    try {
      const r = await exec("git", ["worktree", "list", "--porcelain"], { cwd, on });
      if (r.code === 0) entry.list = parseWorktrees(r.stdout);
    } catch {}
    return entry.list;
  }

  // Where a new space of the project starts: the checkout on main/master.
  async mainCheckout(p) {
    const ps = panes();
    const row = p.rows.find((r) => DEFAULT_BRANCHES.has(r.g.branch));
    if (row) return place(row.w, ps);
    const [on, repo] = JSON.parse(p.repo);
    this.worktrees[p.repo] = null;
    const list = await this.listWorktrees(p.repo, place(p.rows[0].w, ps), on);
    return list.find((x) => DEFAULT_BRANCHES.has(x.branch))?.path ?? list[0]?.path ?? repo.replace(/\/\.git$/, "");
  }

  newSpace(p, m, cx) {
    cx.spawn(async () => {
      const folder = await this.mainCheckout(p);
      openOverlay({ mod: "space-start", kind: "dialog", width: 460, height: 230, props: {
        title: `New space in ${p.name}`,
        folder,
        machine: m ?? "",
      } });
    });
  }

  refreshPrs(list, cx) {
    for (const [key, k] of list) this.prPending.set(key, k);
    if (this.prBusy) return;
    this.prBusy = true;
    cx.spawn(async (cx) => {
      while (this.prPending.size) {
        const [key, at] = this.prPending.entries().next().value;
        const [on, cwd] = JSON.parse(at);
        const entry = this.prs[key] = { pr: this.prs[key]?.pr ?? null, at: Date.now() };
        try {
          const r = await exec("gh", ["pr", "view", "--json", "number,title,state,isDraft,url"], { cwd, on, timeout: 20000 });
          if (r.code === 0) entry.pr = JSON.parse(r.stdout);
          else if (/no pull requests found/i.test(r.stderr)) entry.pr = null;
        } catch {}
        this.prPending.delete(key);
        cx.notify();
      }
      this.prBusy = false;
    });
  }

  refreshMachines(cx) {
    cx.spawn(async cx => {
      try { const r = await hc(["machine", "ls", "--json"]); if (r.code === 0) this.machines = (JSON.parse(r.stdout).machines ?? []).filter((m) => !m.temporary); } catch {}
      cx.notify();
    });
  }

  rebuilt(machine) {
    return machine?.state === "unreachable" && /^a different core answers there \("[^"]+"\)$/.test(machine.why ?? "");
  }

  reconnect(machine, cx) {
    const name = machine.name;
    if (this.reconnecting[name]?.busy) return;
    const state = this.reconnecting[name] ??= { machine, removed: false };
    state.busy = true;
    state.error = null;
    localStorage.setItem("machines.reconnecting", JSON.stringify(this.reconnecting));
    cx.notify();
    cx.spawn(async cx => {
      try {
        const ask = async args => {
          const r = await hc([...args, "--json"]);
          if (r.code !== 0) {
            let error;
            try { error = JSON.parse(r.stdout || r.stderr).error?.message; } catch {}
            throw new Error(error || r.stderr || r.stdout || "Couldn't connect.");
          }
        };
        if (!state.removed) {
          await ask(["machine", "rm", name]);
          state.removed = true;
          localStorage.setItem("machines.reconnecting", JSON.stringify(this.reconnecting));
        }
        const args = ["machine", "add"];
        if (machine.via) args.push("--via", machine.target);
        else args.push(machine.target);
        args.push("--name", name);
        if (machine.session) args.push("--session", machine.session);
        if (machine.temporary) args.push("--temp");
        await ask(args);
        this.folded.delete(name);
        localStorage.setItem("machines.folded", JSON.stringify([...this.folded]));
        delete this.reconnecting[name];
      } catch (e) {
        state.error = String(e.message ?? e);
        state.busy = false;
      }
      localStorage.setItem("machines.reconnecting", JSON.stringify(this.reconnecting));
      this.refreshMachines(cx);
      cx.notify();
    });
  }

  // One look at a time, each place once however often it was asked for meanwhile.
  refreshGit(keys, cx) {
    for (const k of keys) this.pending.add(k);
    if (this.refreshing) return;
    this.refreshing = true;
    cx.spawn(async (cx) => {
      while (this.pending.size) {
        const keys = [...this.pending];
        this.pending.clear();
        for (const key of keys) await this.check(key, cx);
      }
      const used = new Set(Object.values(this.git).filter(Boolean).map((g) => JSON.parse(g.repo)).filter(([on]) => !on).map(([, repo]) => repo));
      for (const repo of this.watching) if (!used.has(repo)) this.watching.delete(repo);
      this.refreshing = false;
      cx.notify();
    });
  }

  // One place's git: its branch and its repo.
  async check(key, cx) {
    const [on, cwd] = JSON.parse(key);
    this.checked[key] = Date.now();
    this.unsure.delete(key);
    try {
      const r = await exec("git", ["branch", "--show-current"], { cwd, on });
      if (r.code !== 0) {
        // Only git's own "no" is remembered as no repo; anything else is asked again.
        if (!/not a git repository/i.test(r.stderr)) this.unsure.add(key);
        else this.git[key] = null;
        this.git[key] ??= null;
        return;
      }
      // The repo's common git dir names the project: the main checkout and every worktree share it.
      const top = await exec("git", ["rev-parse", "--show-toplevel"], { cwd, on });
      const common = await exec("git", ["rev-parse", "--path-format=absolute", "--git-common-dir"], { cwd, on });
      const repo = common.stdout.trim();
      const name = repo.endsWith("/.git") ? base(repo.slice(0, -5)) : base(repo).replace(/\.git$/, "");
      const info = { name, branch: r.stdout.trim() || null, repo: JSON.stringify([on, repo]), linked: repo !== `${top.stdout.trim()}/.git` };
      this.git[key] = info;
      await this.listWorktrees(info.repo, cwd, on);
      if (!on) this.watch(repo, cx);
    } catch {
      // Couldn't ask (the machine is away): keep the group it had, look again later.
      this.git[key] ??= null;
      this.unsure.add(key);
    }
  }

  watch(repo, cx) {
    if (this.watching.has(repo)) return;
    this.watching.add(repo);
    cx.spawn(async (cx) => {
      try {
        while (this.watching.has(repo)) {
          await watchFolder(repo);
          const mine = JSON.stringify([null, repo]);
          if (this.watching.has(repo)) this.refreshGit(Object.keys(this.git).filter((k) => this.git[k]?.repo === mine), cx);
        }
      } catch { this.watching.delete(repo); }
    });
  }

  toggle(key, cx) {
    this.treeFolded.has(key) ? this.treeFolded.delete(key) : this.treeFolded.add(key);
    localStorage.setItem("tree.folded", JSON.stringify([...this.treeFolded]));
    cx.notify();
  }

  // The space's line: its own name if someone named it (other than its repo's, or just a
  // ticket id: the badge shows that), its ticket's short title, the branch on main/master,
  // the PR title, its first named tab (an agent session's title), else the branch.
  label(w, g, branch, pr, ticket) {
    if (!g) return w.name;
    const onlyTicket = ticket && w.name.toLowerCase() === ticket.id.toLowerCase();
    if (w.named && !onlyTicket && w.name !== g.name) return w.name;
    if (ticket) return ticket.short ?? ticket.title;
    branch ??= "detached";
    if (DEFAULT_BRANCHES.has(branch)) return branch;
    return pr?.title ?? (w.tabs ?? []).find((c) => c.named)?.name ?? branch;
  }

  // machine -> { projects: [{ name, repo, rows }], loose: rows, items }, rows: { w, g, branch, pr, ticket }.
  // `items`: projects and loose spaces in Herdr's space order, so a drag (space.move) sticks.
  tree() {
    const sp = spaces(), ps = panes();
    const ready = (w) => this.shown.has(w.id) || where(w, ps) in this.git || Date.now() - (this.born[w.id] ??= Date.now()) > 1500;
    for (const w of sp) if (!this.shown.has(w.id) && ready(w)) this.shown.add(w.id);
    const hosts = new Map();
    for (const w of sp) {
      if (!this.shown.has(w.id)) continue;
      const m = w.machine ?? null;
      if (!hosts.has(m)) hosts.set(m, { projects: new Map(), loose: [] });
      const host = hosts.get(m);
      const g = this.git[where(w, ps)] ?? null;
      if (!g) { host.loose.push({ w, g: null, branch: null, pr: null, ticket: null }); continue; }
      const { branch, ticket } = this.resolve(w, ps, g);
      const pr = branch ? this.prs[JSON.stringify([g.repo, branch])]?.pr ?? null : null;
      const row = { w, g, branch, pr, ticket };
      if (!host.projects.has(g.repo)) host.projects.set(g.repo, { name: g.name, repo: g.repo, rows: [] });
      host.projects.get(g.repo).rows.push(row);
    }
    const pos = new Map(sp.map((w, i) => [w.id, i]));
    const out = new Map();
    for (const [m, host] of hosts) {
      const projects = [...host.projects.values()];
      const items = [
        ...projects.map((p) => ({ key: `p:${p.repo}`, p, rows: p.rows })),
        ...host.loose.map((r) => ({ key: `s:${r.w.id}`, r, rows: [r] })),
      ].sort((a, b) => pos.get(a.rows[0].w.id) - pos.get(b.rows[0].w.id));
      out.set(m, { projects, loose: host.loose, items });
    }
    return out;
  }

  // The rows, under a header per machine.
  grouped(t, collapsed, tree) {
    const remote = [...new Set([...[...tree.keys()].filter(Boolean), ...this.machines.map(m => m.name), ...Object.keys(this.reconnecting)])].sort();
    const loading = m => {
      const layout = machines().find(k => k.name === m)?.layout;
      return layout === "loading" || (!layout && this.machines.some(k => k.name === m && k.state === "connected"))
        || spaces().some(s => (s.machine ?? null) === m && !this.shown.has(s.id));
    };
    const loadingRow = m => h_flex().id(`machine-loading-${m ?? "local"}`).h(28).flex_none().px(collapsed ? 0 : 8).items_center().when(collapsed, el => el.justify_center()).text_size(12).text_color(t.dim).child(collapsed ? "…" : "Loading…");
    return [null, ...remote].flatMap((m) => {
      const host = tree.get(m) ?? { projects: [], loose: [], items: [] };
      const repair = this.reconnecting[m];
      const machine = this.machines.find(k => k.name === m) ?? repair?.machine;
      const connected = !m || machine?.state === "connected";
      const rebuilt = this.rebuilt(machine) || !!repair;
      const folded = this.folded.has(m);
      const icon = svg(ICON(m ? "server" : "monitor")).size(13).flex_none();
      const badge = div().absolute().right(-3).bottom(-2).size(6).rounded(3).border_1().border_color(t.chrome).bg(connected ? t.ansi2 : t.dim);
      const head = h_flex().id(`machine-${m ?? "local"}`).h(26).flex_none().px(collapsed ? 0 : 8).gap(7).items_center().text_size(11).text_color(t.dim)
        .when(collapsed, el => el.mt(4).w(RAIL_CELL).justify_center().rounded(6).tooltip(m ? `${m} · ${connected ? "connected" : (machine?.state ?? "asleep").replace(/_/g, " ")}` : "This computer"))
        .cursor_pointer().hover(s => s.bg(t.hover))
        .on_click((_e, cx) => {
          folded ? this.folded.delete(m) : this.folded.add(m);
          localStorage.setItem("machines.folded", JSON.stringify([...this.folded]));
          cx.notify();
        })
        .when(!collapsed, el => el.child(icon))
        .when(collapsed, el => el.child(div().relative().flex_none().child(icon).when(Boolean(m), el => el.child(badge))))
        .when(!collapsed, el => el.child(div().flex_1().truncate().child(m ?? "This computer"))
          .when(!connected && !rebuilt, el => el.child(div().flex_none().child((machine?.state ?? "asleep").replace(/_/g, " "))))
          .when(rebuilt, el => el.child(h_flex().flex_none().gap(3).items_center()
            .child(div().max_w(140).truncate().child(repair?.error || "rebuilt ·"))
            .child(div().id(`machine-connect-${m}`).text_color(repair?.error ? t.blocked : t.muted)
              .hover(s => s.text_color(t.foreground))
              .tooltip(repair?.error || "This machine was rebuilt or replaced. Click to connect to the new one.")
              .on_click((_e, cx) => { cx.stop_propagation(); this.reconnect(machine, cx); })
              .child(repair?.busy ? "Connecting…" : "Connect"))))
          .when(connected, el => el.child(div().id(`machine-add-${m ?? "local"}`).flex_none().px(4).rounded(4).hover(s => s.bg(t.hover).text_color(t.foreground))
            .tooltip(`New space on ${m ?? "this computer"}`)
            .on_click((_e, cx) => { cx.stop_propagation(); run("space.new", { machine: m ?? "" }); }).child("+")))
          .child(div().size(6).rounded(3).flex_none().bg(connected ? t.ansi2 : t.dim))
          .child(svg(ICON(`chevron-${folded ? "right" : "down"}`)).size(11).flex_none()));
      if (!collapsed && rebuilt) return [head];
      const cell = collapsed ? railCell : (el) => el;
      if (folded) return [cell(head)];
      const rows = host.items.flatMap((i) => i.rows);
      if (!rows.length) {
        const empty = h_flex().id(`machine-new-${m ?? "local"}`).h(28).flex_none().px(collapsed ? 0 : 8).gap(7).items_center().rounded(7)
          .text_size(12).text_color(t.dim).hover(s => s.bg(t.hover).text_color(t.foreground))
          .on_click(() => run("space.new", { machine: m ?? "" }))
          .when(collapsed, el => el.w(RAIL_CELL).rounded(6).justify_center().tooltip(`New space on ${m ?? "this computer"}`)
            .child(h_flex().size(18).rounded(5).border_1().border_color(t.dim).items_center().justify_center()
              .child(svg(ICON("plus")).size(10))))
          .when(!collapsed, el => el.child(svg(ICON("plus")).size(12)).child("New space there"));
        return [cell(head), loading(m) ? loadingRow(m) : cell(empty)];
      }
      if (collapsed) return [cell(head), ...rows.map((r) => this.compact(r, t))];
      const group = `top:${m}`;
      this.topItems[group] = host.items;
      const order = host.items.map((i) => i.key);
      return [
        head,
        ...host.items.map((i) => i.p ? this.project(i.p, m, t, group, order) : this.space(i.r, t, 0, group, order)),
      ];
    });
  }

  chevron(key, folded, t) {
    return div().id(`fold-${key}`).size(14).flex_none().flex().items_center().justify_center().rounded(3).text_color(t.dim)
      .hover(s => s.bg(t.hover).text_color(t.foreground))
      .on_mouse_down("left", (_e, cx) => cx.stop_propagation())
      .on_click((_e, cx) => { cx.stop_propagation(); this.toggle(key, cx); })
      .child(svg(ICON(`chevron-${folded ? "right" : "down"}`)).size(10));
  }

  project(p, m, t, group, order) {
    const key = `p:${p.repo}`;
    const folded = this.treeFolded.has(key);
    const status = urgent(p.rows.map((r) => r.w.status));
    const id = `${m ?? "local"}-${p.name}`;
    const head = h_flex().id(`project-${id}`).h(28).flex_none().pl(4).pr(6).gap(6).items_center().rounded(7).mt(2)
      .cursor_pointer().hover(s => s.bg(t.hover))
      .tooltip("Right-click: open a worktree")
      .on_mouse_down("left", () => this.press("top", key, group))
      .on_mouse_down("right", () => openOverlay({ mod: "worktree", kind: "dialog", width: 560, height: 480, props: { space: p.rows[0].w.id, action: "open" } }))
      .child(this.chevron(key, folded, t))
      .child(h_flex().size(18).flex_none().rounded(5).bg(hue(p.name)).items_center().justify_center().text_size(10.5).font_bold().text_color("#ffffff").child([...p.name][0]?.toUpperCase() ?? "?"))
      .child(div().flex_1().min_w(0).truncate().font_semibold().text_color(t.foreground).child(p.name))
      .when(folded && (status === "blocked" || status === "done" || status === "working"), el => el.child(this.status(status, t, `project-${id}`)))
      .child(div().id(`project-open-${id}`).flex_none().px(4).rounded(4).text_color(t.dim).hover(s => s.bg(t.raised).text_color(t.foreground))
        .tooltip("New space on main")
        .on_mouse_down("left", (_e, cx) => cx.stop_propagation())
        .on_click((_e, cx) => { cx.stop_propagation(); this.newSpace(p, m, cx); })
        .child("+"));
    const spaceOrder = spaces().map((s) => s.id);
    return this.draggable(v_flex().id(`project-block-${id}`).flex_none().gap(1), t, "top", key, group, order)
      .child(head)
      .when(!folded, (el) => el.children(p.rows.map((r) => this.space(r, t, 1, p.repo, spaceOrder))));
  }

  pill(id, text, color, t, tip, onClick) {
    return div().id(id).flex_none().px(5).h(17).rounded(4).flex().items_center().text_size(10.5).font_semibold()
      .bg(color + "22").text_color(color).hover(s => s.bg(color + "40"))
      .when(Boolean(tip), el => el.tooltip(tip))
      .on_mouse_down("left", (_e, cx) => cx.stop_propagation())
      .on_click((_e, cx) => { cx.stop_propagation(); onClick(); })
      .child(text);
  }

  press(kind, id, group) {
    this.drag = { kind, id, group, over: id };
  }

  draggable(el, t, kind, id, group, order) {
    const d = this.drag?.kind === kind ? this.drag : null;
    const from = order.indexOf(d?.id), here = order.indexOf(id);
    return el.relative()
      .when(d?.id === id && d.over !== id, (el) => el.opacity(0.5))
      .when(Boolean(d) && d.over === id && d.id !== id, (el) => el.child(
        div().absolute().left(0).right(0).h(2).bg(t.accent)
          .when(from < here, (line) => line.bottom(-1))
          .when(from > here, (line) => line.top(-1))))
      .on_mouse_move((_e, cx) => {
        const d = this.drag;
        if (d?.kind !== kind) return;
        const over = d.group === group ? id : null;
        if (d.over !== over) { d.over = over; cx.notify(); }
      });
  }

  // A release lands where the drop line shows, even off the rows (below the last
  // one): `over` keeps the last block hovered in the dragged one's group.
  // A release where the press was is a click.
  drop(cx) {
    const d = this.drag;
    this.drag = null;
    if (!d) return;
    cx.notify();
    if (d.over === null) return;
    if (d.kind === "tab") {
      const w = spaces().find((s) => s.id === d.group);
      if (d.over !== d.id) run("tab.move", { id: d.id, index: (w?.tabs ?? []).findIndex((c) => c.id === d.over) + 1 });
      else {
        if (!w?.active) run("space.select", { id: d.group });
        run("tab.select", { id: d.id });
      }
    } else if (d.kind === "space") {
      if (d.over !== d.id) run("space.move", { id: d.id, index: spaces().findIndex((s) => s.id === d.over) + 1 });
      else run("space.select", { id: d.id });
    } else if (d.over === d.id) {
      if (d.id.startsWith("p:")) this.toggle(d.id, cx);
      else run("space.select", { id: d.id.slice(2) });
    } else this.moveItem(d);
  }

  // Each space.move shifts later indexes, so the batch is replayed on a copy.
  moveItem(d) {
    const items = [...(this.topItems[d.group] ?? [])];
    const from = items.findIndex((i) => i.key === d.id), to = items.findIndex((i) => i.key === d.over);
    if (from < 0 || to < 0) return;
    const [item] = items.splice(from, 1);
    items.splice(items.findIndex((i) => i.key === d.over) + (from < to ? 1 : 0), 0, item);
    const ids = items.flatMap((i) => i.rows.map((r) => r.w.id));
    const mine = new Set(ids);
    const order = spaces().map((s) => s.id);
    let next = 0;
    const target = order.map((id) => (mine.has(id) ? ids[next++] : id));
    for (let i = 0; i < target.length; i++) {
      const at = order.indexOf(target[i]);
      if (at === i) continue;
      run("space.move", { id: target[i], index: i + 1 });
      order.splice(i, 0, order.splice(at, 1)[0]);
    }
  }

  // depth 1: under a project ("space" drag); 0: straight under its machine, beside
  // the projects ("top" drag).
  space({ w, g, branch, pr, ticket }, t, depth, group, order) {
    const key = `s:${w.id}`;
    const folded = this.treeFolded.has(key);
    const on = w.active;
    const name = this.label(w, g, branch, pr, ticket);
    const colors = shared("space.colors") ?? {};
    const color = colors[w.id] ?? "ansi6";
    const fill = color.startsWith("#") ? color : (MARK[color] ?? t[color]);
    const prColor = !pr ? null : pr.state === "MERGED" ? t.ansi5 : pr.state === "CLOSED" ? t.ansi1 : pr.isDraft ? t.muted : t.ansi2;
    const kind = depth ? "space" : "top", id = depth ? w.id : key;
    const head = h_flex().id(`space-${w.id}`).h(28).flex_none().pl(depth ? 22 : 4).pr(6).gap(6).items_center().rounded(7)
      .when(on, (el) => el.bg(t.selected))
      .when(!on, (el) => el.hover((s) => s.bg(t.hover)))
      .on_mouse_down("left", (e) => {
        if (e.click_count === 2) {
          this.drag = null;
          openOverlay({ mod: "prompt", kind: "dialog", width: 420, height: 210, props: {
            title: "Rename space", value: name, hint: "Empty: back to the automatic name.",
            command: { name: "space.rename", args: { id: w.id } },
          } });
          return;
        }
        this.press(kind, id, group);
      })
      .on_mouse_down("right", () => openOverlay({ mod: "menu", kind: "popup", width: 200, height: 260, props: { tab: "space", target: { id: w.id } } }))
      .child(this.chevron(key, folded, t))
      .when(depth === 0, (el) => el.child(h_flex().size(18).flex_none().rounded(5).bg(fill).items_center().justify_center().text_size(10.5).font_bold().text_color("#ffffff").child([...w.name][0]?.toUpperCase() ?? "?")))
      .child(div().id(`space-title-${w.id}`).flex_1().min_w(0).truncate().text_color(on ? t.foreground : t.muted).tooltip(name).child(name))
      .when(folded && w.status && w.status !== "idle", (el) => el.child(this.status(w.status, t, `space-${w.id}`)))
      .when(Boolean(ticket), (el) => el.child(this.pill(`ticket-${w.id}`, ticket.id, t.accent, t,
        [ticket.status, ticket.title].filter(Boolean).join(" · "), () => ticket.url && openUrl(ticket.url))))
      .when(Boolean(pr), (el) => el.child(this.pill(`pr-${w.id}`, `#${pr.number}`, prColor, t,
        `${pr.isDraft ? "Draft · " : ""}${pr.state.toLowerCase()} · ${pr.title}`, () => openUrl(pr.url))));
    const ps = panes();
    // The space and its tabs move as one block, so the drop line goes above or below all of it.
    const tabOrder = (w.tabs ?? []).map((c) => c.id);
    return this.draggable(v_flex().id(`space-block-${w.id}`).flex_none().gap(1), t, kind, id, group, order)
      .child(head)
      .when(!folded, (el) => el.children((w.tabs ?? []).map((c) => this.tab(c, w, ps, t, depth, tabOrder))));
  }

  tab(c, w, ps, t, depth, order) {
    const program = ps.find(p => p.tab === c.id && p.program?.agent)?.program ?? ps.find(p => p.tab === c.id)?.program;
    const name = c.named ? c.name : program?.name ?? `Tab ${c.name}`;
    const on = w.active && c.active;
    return this.draggable(h_flex().id(`tab-${c.id}`), t, "tab", c.id, w.id, order).h(24).flex_none().pl(depth ? 50 : 32).pr(6).gap(7).items_center().rounded(6).text_size(12.5)
      .when(on, (el) => el.bg(t.raised))
      .when(!on, (el) => el.hover((s) => s.bg(t.hover)))
      .when(c.settled, (el) => el.opacity(0.6))
      .on_mouse_down("left", (e) => {
        if (e.click_count === 2) { this.drag = null; run("tab.rename", { id: c.id }); }
        else this.press("tab", c.id, w.id);
      })
      .on_mouse_down("right", (_e, cx) => { cx.stop_propagation(); openOverlay({ mod: "menu", kind: "popup", width: 200, props: { tab: "tab", target: { id: c.id, space: w.id } } }); })
      .child(program?.icon
        ? (program.tint ? svg(program.icon).size(13).flex_none().text_color(on ? t.foreground : t.muted) : image(program.icon).size(13).flex_none())
        : svg(ICON("terminal")).size(13).flex_none().text_color(t.dim))
      .child(div().flex_1().min_w(0).truncate().text_color(on ? t.foreground : t.muted).child(c.zoomed ? `${name} Z` : name))
      .when(Boolean(c.status), (el) => el.child(this.status(c.status, t, `tab-${c.id}`)));
  }

  // The status mark (spinner, dot or ring), its word in a tooltip. `id`: unique per row.
  status(status, t, id) {
    const word = { working: "running", blocked: "needs you", done: "done", idle: "idle" }[status];
    const mark = status === "working" ? svg(ICON("spinner")).size(11).flex_none().text_color(t.working).spin(900)
      : status === "idle" ? div().size(7).flex_none().rounded(4).border(1.5).border_color(t.idle ?? t.dim)
      : div().size(7).flex_none().rounded(4).bg(t[status] ?? t.dim);
    return h_flex().id(`status-${id}`).flex_none().w(14).h(14).items_center().justify_center().when(Boolean(word), (el) => el.tooltip(word)).child(mark);
  }

  compact({ w }, t) {
    return railCell(h_flex()
      .id(`space-${w.id}`)
      .relative()
      .w(RAIL_CELL)
      .h(26)
      .rounded(6)
      .justify_center()
      .items_center()
      .when(w.active, (el) => el.bg(t.selected))
      .when(!w.active, (el) => el.hover((s) => s.bg(t.hover)))
      .tooltip(w.name)
      .on_click(() => run("space.select", { id: w.id }))
      .child(div().text_color(w.active ? t.foreground : t.muted).child(String(w.index)))
      .child(div().absolute().right(5).text_color(tone(t, w.status)).child(glyph(w.status))));
  }

  // agent.next / agent.prev follow the tree: machine, project, space, tab.
  orderAgents(tree) {
    const pos = new Map();
    for (const host of tree.values()) for (const r of host.items.flatMap((i) => i.rows)) pos.set(r.w.id, pos.size);
    const list = agents().map((a, i) => ({ a, i }));
    list.sort((x, y) => (pos.get(x.a.space) ?? 1e9) - (pos.get(y.a.space) ?? 1e9) || x.a.tab_index - y.a.tab_index || x.i - y.i);
    setAgentOrder(list.map(({ a }) => a.address));
  }

  render() {
    const t = theme();
    const collapsed = narrow();
    const sp = spaces();
    const ids = new Set(sp.map(p => p.id));
    const kept = Object.fromEntries(Object.entries(shared("space.colors") ?? {}).filter(([id]) => ids.has(id)));
    let changed = Object.keys(kept).length !== Object.keys(shared("space.colors") ?? {}).length;
    for (const p of sp) {
      if (kept[p.id] || p.name === "~") continue;
      const uses = c => Object.values(kept).filter(v => v === c).length;
      kept[p.id] = PALETTE.reduce((best, c) => uses(c) < uses(best) ? c : best);
      changed = true;
    }
    if (changed) setShared("space.colors", kept);
    const tree = this.tree();
    this.orderAgents(tree);
    return v_flex().id("root").size_full().min_h(0).bg(t.chrome).text_size(13)
      .on_window_mouse_up("left", (_e, cx) => this.drop(cx))
      // A release outside the window sends no event.
      .on_window_mouse_move((e, cx) => {
        if (this.drag && e.pressed_button !== "left") { this.drag = null; cx.notify(); }
      })
      .child(h_flex().h(31).pl(16).pr(10).items_center().justify_between().text_size(11.5).text_color(t.dim)
        .when(collapsed, el => el.pl(0).pr(0).justify_center())
        .when(!collapsed, el => el.child("Projects"))
        .child(div().id("space-new").size(26).flex_none().flex().items_center().justify_center().rounded(6).hover(s => s.bg(t.hover).text_color(t.foreground))
          .tooltip("New space")
          .on_click(() => run("space.new")).child(svg(ICON("plus")).size(14))))
      .child(v_flex().flex_1().min_h(0).px(collapsed ? 0 : 8).pb(14).gap(1).overflow_y_scrollbar().mode("always")
        .children(this.grouped(t, collapsed, tree)));
  }
}
