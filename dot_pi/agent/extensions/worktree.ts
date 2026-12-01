// Git worktree management as agent-callable tools.
// Layout: <root>/<repo>/<branch-slug>, root defaults to ~/.pi/agent/worktrees,
// overridable via ~/.pi/agent/worktree.json { "worktreeRoot": "..." }.

import { homedir } from "node:os";
import { mkdir, readFile, realpath } from "node:fs/promises";
import { basename, isAbsolute, join, resolve } from "node:path";
import type { ExtensionAPI, ToolDefinition } from "@earendil-works/pi-coding-agent";
import { StringEnum } from "@earendil-works/pi-ai";
import { Type } from "typebox";

const DEFAULT_ROOT = join(homedir(), ".pi", "agent", "worktrees");
const CONFIG_PATH = join(homedir(), ".pi", "agent", "worktree.json");

async function worktreeRoot(): Promise<string> {
	try {
		const cfg = JSON.parse(await readFile(CONFIG_PATH, "utf8"));
		if (typeof cfg.worktreeRoot === "string" && cfg.worktreeRoot.startsWith("~/")) {
			return join(homedir(), cfg.worktreeRoot.slice(2));
		}
		if (typeof cfg.worktreeRoot === "string" && cfg.worktreeRoot) return resolve(cfg.worktreeRoot);
	} catch {}
	return DEFAULT_ROOT;
}

type GitResult = { stdout: string; stderr: string; code: number };

async function git(
	pi: ExtensionAPI,
	cwd: string,
	args: string[],
	signal?: AbortSignal,
): Promise<GitResult> {
	const r = await pi.exec("git", args, { cwd, signal, timeout: 60_000 });
	return { stdout: r.stdout ?? "", stderr: r.stderr ?? "", code: r.code ?? 1 };
}

async function gitOut(pi: ExtensionAPI, cwd: string, args: string[], signal?: AbortSignal): Promise<string> {
	const r = await git(pi, cwd, args, signal);
	if (r.code !== 0) throw new Error(`git ${args[0]} failed: ${r.stderr.trim() || r.stdout.trim()}`);
	return r.stdout;
}

interface WorktreeEntry {
	path: string;
	head: string;
	branch: string | null; // null when detached / bare
	bare: boolean;
	main: boolean;
}

function parsePorcelain(out: string): WorktreeEntry[] {
	const entries: WorktreeEntry[] = [];
	let cur: Partial<WorktreeEntry> = {};
	const flush = () => {
		if (cur.path) {
			entries.push({
				path: cur.path,
				head: cur.head ?? "",
				branch: cur.branch ?? null,
				bare: cur.bare ?? false,
				main: entries.length === 0,
			});
		}
		cur = {};
	};
	for (const line of out.split("\n")) {
		if (line.startsWith("worktree ")) {
			flush();
			cur.path = line.slice("worktree ".length);
		} else if (line.startsWith("HEAD ")) cur.head = line.slice(5);
		else if (line.startsWith("branch ")) cur.branch = line.slice(7).replace(/^refs\/heads\//, "");
		else if (line === "bare") cur.bare = true;
		else if (line === "detached") cur.branch = null;
	}
	flush();
	return entries;
}

const slug = (s: string) => s.trim().replace(/[/\s]+/g, "-");
const stripAt = (s: string) => (s.startsWith("@") ? s.slice(1) : s);

// macOS /var -> /private/var etc.: compare through realpath when the path exists
async function real(p: string): Promise<string> {
	try {
		return await realpath(p);
	} catch {
		return resolve(p);
	}
}

const schema = Type.Object({
	action: StringEnum(["list", "create", "remove", "prune"] as const),
	branch: Type.Optional(Type.String({ description: "create: branch to check out (created from startPoint if missing); remove: branch name of the worktree" })),
	name: Type.Optional(Type.String({ description: "create: directory name under the root (default: branch with / replaced by -)" })),
	startPoint: Type.Optional(Type.String({ description: "create: commit/branch/tag to branch from (default HEAD)" })),
	target: Type.Optional(Type.String({ description: "remove: worktree path or branch name" })),
	force: Type.Optional(Type.Boolean({ description: "remove: remove even with uncommitted changes (default false)" })),
	repo: Type.Optional(Type.String({ description: "repository to operate on (default: current working directory)" })),
});

type Params = {
	action: "list" | "create" | "remove" | "prune";
	branch?: string;
	name?: string;
	startPoint?: string;
	target?: string;
	force?: boolean;
	repo?: string;
};

export default function worktreeExtension(pi: ExtensionAPI) {
	const tool: ToolDefinition = {
		name: "worktree",
		label: "Worktree",
		description:
			"Manage git worktrees for the current repository. Layout: <root>/<repo>/<branch>. " +
			"list: show all worktrees; create: new checkout on a branch (branch created from startPoint if missing); " +
			"remove: delete a linked checkout (refuses when dirty unless force; the branch itself is kept); prune: clean stale worktree metadata.",
		promptSnippet: "Manage git worktrees (list/create/remove/prune) under ~/.pi/agent/worktrees",
		promptGuidelines: [
			"Use the worktree tool to isolate risky or parallel work in its own checkout instead of switching branches in the current one.",
		],
		parameters: schema,
		executionMode: "sequential",

		async execute(_toolCallId, params: Params, signal, _onUpdate, ctx) {
			const repoArg = params.repo ? stripAt(params.repo) : ctx.cwd;
			const repo = (await git(pi, repoArg, ["rev-parse", "--show-toplevel"], signal)).stdout.trim();
			if (!repo) throw new Error(`${repoArg} is not inside a git repository`);

			const root = await worktreeRoot();
			const list = parsePorcelain(await gitOut(pi, repo, ["worktree", "list", "--porcelain"], signal));

			if (params.action === "list") {
				const lines = list.map((w) => {
					const tag = w.main ? " [main]" : w.path.startsWith(root + "/") ? " [managed]" : "";
					const br = w.branch ? w.branch : "(detached)";
					return `${w.path}  ${br}${tag}`;
				});
				return {
					content: [{ type: "text", text: lines.length ? lines.join("\n") : "no worktrees" }],
					details: { root, worktrees: list },
				};
			}

			if (params.action === "prune") {
				const out = await gitOut(pi, repo, ["worktree", "prune", "-v"], signal);
				return { content: [{ type: "text", text: out.trim() || "nothing to prune" }], details: { output: out.trim() } };
			}

			if (params.action === "create") {
				if (!params.branch?.trim()) throw new Error("create requires branch");
				const branch = params.branch.trim();
				const dir = slug(params.name || branch);
				const path = join(root, basename(repo), dir);

				const existing = list.find((w) => w.path === path);
				if (existing) {
					return {
						content: [{ type: "text", text: `worktree already exists at ${path} on ${existing.branch ?? "(detached)"}` }],
						details: { path, branch: existing.branch },
					};
				}

				const branchExists =
					(await git(pi, repo, ["branch", "--list", branch], signal)).stdout.trim() !== "";
				const args = branchExists
					? ["worktree", "add", path, branch]
					: ["worktree", "add", ...(params.startPoint ? ["-b", branch, path, params.startPoint] : ["-b", branch, path])];
				await mkdir(join(root, basename(repo)), { recursive: true });
				await gitOut(pi, repo, args, signal);
				const created = parsePorcelain(await gitOut(pi, repo, ["worktree", "list", "--porcelain"], signal))
					.find((w) => w.path === path);
				return {
					content: [{ type: "text", text: `created worktree at ${path} on ${branch}${branchExists ? " (existing branch)" : ""}` }],
					details: { path, branch, existed: !!branchExists, entry: created },
				};
			}

			// remove
			const t = params.target ? stripAt(params.target) : "";
			const byBranch = list.find((w) => w.branch === t);
			const target = isAbsolute(t) ? await real(t) : byBranch?.path;
			let wt: WorktreeEntry | undefined;
			for (const w of list) {
				if ((await real(w.path)) === target) {
					wt = w;
					break;
				}
			}
			if (!wt) throw new Error(`no worktree matching "${t}" (use a linked checkout path or its branch name)`);
			if (wt.main) throw new Error(`refusing to remove the main worktree at ${wt.path}`);
			const status = await git(pi, wt.path, ["status", "--porcelain"], signal);
			if (status.stdout.trim() && !params.force) {
				throw new Error(`worktree ${wt.path} has uncommitted changes; pass force: true to remove anyway`);
			}
			await gitOut(pi, repo, ["worktree", "remove", ...(params.force ? ["--force"] : []), wt.path], signal);
			return {
				content: [{ type: "text", text: `removed worktree ${wt.path} (branch ${wt.branch ?? "(detached)"} kept)` }],
				details: { removed: wt.path, branch: wt.branch },
			};
		},
	};

	pi.registerTool(tool);
}
