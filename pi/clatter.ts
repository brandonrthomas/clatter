/**
 * Clatter for pi: puts a pi session on the Clatter bus (see ../ARCHITECTURE.md).
 *
 * - session_start registers this pi process (process.pid, the pid `bus_find_self` walks to) in the
 *   shared registry with harness "pi", mode "manual". session_shutdown removes the entry if it's ours.
 * - The relay never wakes pi sessions. Instead this extension watches its own mailbox and shows the
 *   unread count in pi's status line; `/clat recv` reads the inbox and hands it to the model as one
 *   turn (only when pi is idle).
 * - Identity is never passed in: the bus scripts find this session by walking their process
 *   ancestry to the `pi` process and matching its pid in the registry. So the model's own bash
 *   calls (e.g. a reply via bus-send.sh) resolve to this session too, and can't claim another.
 * - Message text is sent verbatim. Unlike Claude Code's /clat, pi doesn't compose it from context.
 */
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const ROOT = process.env.CLATTER_ROOT || path.join(os.homedir(), ".claude", "clatter");
const SCRIPTS = path.join(ROOT, "scripts");
const SAFE_SID = /^[A-Za-z0-9_-]+$/;
const SUBCOMMANDS = ["recv", "peers", "status", "ask", "send", "broadcast", "clear", "desc", "doctor", "mode"];

export default function (pi: ExtensionAPI) {
	let sid = "";
	let sessionFile = "";
	let cwd = "";
	let watcher: fs.FSWatcher | undefined;
	let lastCount = 0;

	const installed = () => fs.existsSync(path.join(SCRIPTS, "bus-register.sh"));
	const regFile = () => path.join(ROOT, "registry", `${sid}.json`);
	const mailbox = () => path.join(ROOT, "mailbox", sid);

	const bus = (args: string[]) => pi.exec("bash", [path.join(SCRIPTS, "bus.sh"), ...args], { cwd });

	// (Re-)register unless the entry is already ours or held by another live process. A stale entry
	// (pi crashed, then this session was resumed) carries a dead pid, and identity resolves by pid.
	const register = async () => {
		if (!sid) return;
		try {
			const held = JSON.parse(fs.readFileSync(regFile(), "utf8")).pid;
			if (held === process.pid) return;
			try {
				process.kill(held, 0);
				return; // another live process holds this session's entry; leave it
			} catch (e: any) {
				if (e?.code !== "ESRCH") return; // exists but isn't ours to signal: treat as live
			}
		} catch {
			// no entry (or unreadable): register below
		}
		await pi.exec(
			"bash",
			[
				path.join(SCRIPTS, "bus-register.sh"),
				"--sessionid", sid,
				"--pid", String(process.pid),
				"--cwd", cwd,
				"--mode", "manual",
				"--harness", "pi",
				...(sessionFile ? ["--session-file", sessionFile] : []),
			],
			{ cwd },
		);
	};

	const pending = () => {
		try {
			return fs.readdirSync(mailbox()).filter((f) => f.endsWith(".json") && !f.startsWith(".")).length;
		} catch {
			return 0;
		}
	};

	const refresh = (ctx: { hasUI: boolean; ui: any }) => {
		const n = pending();
		if (ctx.hasUI) {
			ctx.ui.setStatus("clatter", n > 0 ? `✉ ${n} clatter` : undefined);
			if (n > lastCount) ctx.ui.notify(`Clatter: ${n} unread message(s). Run /clat recv to read.`, "info");
		}
		lastCount = n;
	};

	const stop = () => {
		watcher?.close();
		watcher = undefined;
	};

	pi.on("session_start", async (_event, ctx) => {
		stop();
		if (!installed()) return;
		const id = ctx.sessionManager.getSessionId();
		if (!id || !SAFE_SID.test(id)) {
			if (ctx.hasUI) ctx.ui.notify(`Clatter: session id '${id}' isn't a safe bus key; not registering`, "warning");
			return;
		}
		sid = id;
		sessionFile = ctx.sessionManager.getSessionFile() ?? "";
		cwd = ctx.cwd;
		lastCount = 0;
		await register();
		fs.mkdirSync(path.join(mailbox(), "archive"), { recursive: true });
		watcher = fs.watch(mailbox(), () => refresh(ctx));
		refresh(ctx);
	});

	pi.on("session_shutdown", async (_event, ctx) => {
		stop();
		if (ctx.hasUI) ctx.ui.setStatus("clatter", undefined);
		if (!sid) return;
		try {
			const entry = JSON.parse(fs.readFileSync(regFile(), "utf8"));
			if (entry.pid === process.pid) fs.unlinkSync(regFile());
		} catch {
			// already gone
		}
		sid = "";
	});

	pi.registerCommand("clat", {
		description: "Clatter bus: recv | peers | status | ask <name> <question> | send <name> <msg> | broadcast <msg> | clear | desc [text] | doctor",
		getArgumentCompletions: (prefix) => {
			const hits = SUBCOMMANDS.filter((s) => s.startsWith(prefix.trim()));
			return hits.length > 0 ? hits.map((s) => ({ value: s, label: s })) : null;
		},
		handler: async (args, ctx) => {
			if (!installed() || !sid) {
				ctx.ui.notify("Clatter isn't installed or this session isn't on the bus.", "warning");
				return;
			}
			await register(); // self-heal if the entry was pruned
			const text = args.trim();
			const sub = text.split(/\s+/, 1)[0] || "status";
			const rest = text.slice(sub.length).trim();
			let argv: string[];
			if (sub === "ask" || sub === "send") {
				const target = rest.split(/\s+/, 1)[0] ?? "";
				argv = [sub, target, rest.slice(target.length).trim()];
			} else if (sub === "broadcast") {
				argv = [sub, rest];
			} else if (sub === "recv") {
				if (!ctx.isIdle()) {
					ctx.ui.notify("pi is busy; run /clat recv once it's idle.", "warning");
					return;
				}
				argv = ["recv"];
			} else {
				argv = [sub, ...(rest ? rest.split(/\s+/) : [])];
			}

			const res = await bus(argv);
			const out = `${res.stdout}${res.stderr}`.trim();
			refresh(ctx);
			if (sub === "recv" && out.includes("═══ clatter:")) {
				pi.sendMessage({ customType: "clatter", content: out, display: true }, { triggerTurn: true });
			} else if (out) {
				pi.sendMessage({ customType: "clatter", content: out, display: true });
			}
		},
	});
}
