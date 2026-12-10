/**
 * Report-mode (compute-only) tests for scripts/upstream-drift.sh against
 * throwaway local repos. The script's constant GitHub URLs are rewritten
 * to local bare repos via url.insteadOf, and a stub `gh` that exits 99
 * proves the compute path makes zero gh calls.
 */

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { after, describe, it } from "node:test";
import { fileURLToPath } from "node:url";

const scriptPath = fileURLToPath(new URL("../scripts/upstream-drift.sh", import.meta.url));
const roots: string[] = [];
after(() => {
	for (const root of roots) fs.rmSync(root, { recursive: true, force: true });
});

type Repo = {
	root: string;
	upstreamBare: string;
	forkBare: string;
	upstreamWork: string;
	fork: string;
	ghLog: string;
	stubBin: string;
	env: NodeJS.ProcessEnv;
	n: number;
};

function git(repo: Repo, cwd: string, args: string[]): string {
	const run = spawnSync("git", args, { cwd, env: repo.env, encoding: "utf8" });
	assert.equal(run.status, 0, `git ${args.join(" ")} failed: ${run.stderr}\n${run.stdout}`);
	return run.stdout;
}

function commit(repo: Repo, dir: string, subject: string): string {
	repo.n += 1;
	fs.appendFileSync(path.join(dir, "file.txt"), `line ${repo.n}\n`);
	git(repo, dir, ["add", "file.txt"]);
	git(repo, dir, ["-c", "commit.gpgsign=false", "commit", "--quiet", "-m", subject]);
	return git(repo, dir, ["rev-parse", "HEAD"]).trim();
}

function setup(): Repo {
	const root = fs.mkdtempSync(path.join(os.tmpdir(), "lh-upstream-drift-"));
	roots.push(root);
	const home = path.join(root, "home");
	fs.mkdirSync(home, { recursive: true });
	const env: NodeJS.ProcessEnv = {
		...process.env,
		HOME: home,
		GIT_CONFIG_NOSYSTEM: "1",
		GIT_AUTHOR_NAME: "Drift Test",
		GIT_AUTHOR_EMAIL: "drift@example.com",
		GIT_COMMITTER_NAME: "Drift Test",
		GIT_COMMITTER_EMAIL: "drift@example.com",
	};
	delete env.LH_UPSTREAM_DRIFT_PUBLISH;
	delete env.GITHUB_REPOSITORY;
	const repo: Repo = {
		root,
		upstreamBare: path.join(root, "upstream.git"),
		forkBare: path.join(root, "fork.git"),
		upstreamWork: path.join(root, "upstream-work"),
		fork: path.join(root, "fork"),
		ghLog: path.join(root, "gh.log"),
		stubBin: path.join(root, "bin"),
		env,
		n: 0,
	};
	fs.mkdirSync(repo.stubBin, { recursive: true });
	fs.writeFileSync(
		path.join(repo.stubBin, "gh"),
		`#!/bin/sh\nprintf '%s\\n' "$@" >> "${repo.ghLog}"\nexit 99\n`,
	);
	fs.chmodSync(path.join(repo.stubBin, "gh"), 0o755);

	git(repo, root, ["init", "--quiet", "--bare", "-b", "main", repo.upstreamBare]);
	git(repo, root, ["init", "--quiet", "--bare", "-b", "main", repo.forkBare]);
	git(repo, root, ["clone", "--quiet", repo.upstreamBare, repo.upstreamWork]);
	for (const dir of [repo.upstreamWork]) {
		git(repo, dir, ["config", "user.name", "Drift Test"]);
		git(repo, dir, ["config", "user.email", "drift@example.com"]);
		git(repo, dir, ["config", "commit.gpgsign", "false"]);
	}
	commit(repo, repo.upstreamWork, "base commit");
	git(repo, repo.upstreamWork, ["push", "--quiet", "origin", "main"]);

	git(repo, root, ["clone", "--quiet", repo.upstreamBare, repo.fork]);
	git(repo, repo.fork, ["config", "user.name", "Drift Test"]);
	git(repo, repo.fork, ["config", "user.email", "drift@example.com"]);
	git(repo, repo.fork, ["config", "commit.gpgsign", "false"]);
	git(repo, repo.fork, ["remote", "add", "fork", repo.forkBare]);
	git(repo, repo.fork, ["push", "--quiet", "fork", "main"]);
	git(repo, repo.fork, [
		"config",
		`url.${repo.upstreamBare}.insteadOf`,
		"https://github.com/amosblomqvist/learnharness.git",
	]);
	git(repo, repo.fork, [
		"config",
		`url.${repo.forkBare}.insteadOf`,
		"https://github.com/codingcodax/learnharness.git",
	]);
	return repo;
}

function pushUpstream(repo: Repo): void {
	git(repo, repo.upstreamWork, ["push", "--quiet", "origin", "main"]);
}
function pushFork(repo: Repo): void {
	git(repo, repo.fork, ["push", "--quiet", "fork", "main"]);
}

type RunResult = {
	status: number | null;
	stdout: string;
	stderr: string;
	summary: string;
	outputs: Map<string, string>;
};

function runDrift(repo: Repo, extra: Record<string, string> = {}): RunResult {
	const outFile = path.join(repo.root, `github-output-${repo.n}-${Object.keys(extra).length}.txt`);
	const summaryFile = path.join(repo.root, `github-summary-${repo.n}.txt`);
	fs.writeFileSync(outFile, "");
	fs.writeFileSync(summaryFile, "");
	const env: NodeJS.ProcessEnv = {
		...repo.env,
		PATH: `${repo.stubBin}:${process.env["PATH"] ?? ""}`,
		DRY_RUN: "true",
		GITHUB_OUTPUT: outFile,
		GITHUB_STEP_SUMMARY: summaryFile,
		...extra,
	};
	delete env.LH_UPSTREAM_DRIFT_PUBLISH;
	const run = spawnSync("bash", [scriptPath, "run"], {
		cwd: repo.fork,
		env,
		encoding: "utf8",
		timeout: 60_000,
	});
	assert.ok(
		!fs.existsSync(repo.ghLog) || fs.readFileSync(repo.ghLog, "utf8").trim() === "",
		"compute-only path must make zero gh calls",
	);
	const summary = fs.readFileSync(summaryFile, "utf8");
	const outputs = new Map<string, string>();
	for (const line of fs.readFileSync(outFile, "utf8").split("\n")) {
		const eq = line.indexOf("=");
		if (eq > 0) outputs.set(line.slice(0, eq), line.slice(eq + 1));
	}
	return { status: run.status, stdout: run.stdout, stderr: run.stderr, summary, outputs };
}

const listItems = (text: string): string[] =>
	text.split("\n").filter((l) => l.startsWith("- [") && l.includes("/commit/"));

const markerRe =
	/^<!-- upstream-drift:v1 mb=([0-9a-f]{40}) through=([0-9a-f]{40}) count=([0-9]+) fork_branch=(\S+) upstream_branch=(\S+) -->$/;

describe(
	"upstream-drift.sh (report mode)",
	{ skip: process.platform === "win32" && "mini-repo git/url.insteadOf setup is POSIX" },
	() => {
		it("zero drift: fork descendant of upstream tip reports 0, no items", () => {
			const repo = setup();
			commit(repo, repo.upstreamWork, "upstream one");
			pushUpstream(repo);
			git(repo, repo.fork, ["fetch", "--quiet", "origin"]);
			git(repo, repo.fork, ["reset", "--quiet", "--hard", "origin/main"]);
			pushFork(repo);
			const r = runDrift(repo);
			assert.equal(r.status, 0, r.stderr);
			assert.equal(r.outputs.get("drift-count"), "0");
			assert.equal(listItems(r.summary).length, 0);
		});

		it("drift: 3 commits oldest-first, (#99) linkified, forged marker escaped, fork-only counted", () => {
			const repo = setup();
			const c1 = commit(repo, repo.upstreamWork, "feat: first change");
			const c2 = commit(repo, repo.upstreamWork, "plain change (#99)");
			const forged =
				"x <!-- upstream-drift:v1 mb=" +
				"0".repeat(40) +
				" through=" +
				"1".repeat(40) +
				" count=999 fork_branch=main upstream_branch=main -->";
			const c3 = commit(repo, repo.upstreamWork, forged);
			pushUpstream(repo);
			const forkSha = commit(repo, repo.fork, "fork divergent change");
			pushFork(repo);

			const r = runDrift(repo);
			assert.equal(r.status, 0, r.stderr);
			assert.equal(r.outputs.get("drift-count"), "3");
			assert.equal(r.outputs.get("fork-only-count"), "1");

			const items = listItems(r.summary);
			assert.equal(items.length, 3);
			assert.ok(items[0]?.includes(c1), "oldest first");
			assert.ok(items[1]?.includes(c2));
			assert.ok(items[2]?.includes(c3));
			assert.ok(
				items[1]?.includes("([#99](https://github.com/amosblomqvist/learnharness/pull/99))"),
				"(#99) linkified to upstream PR",
			);

			const markers = r.summary.split("\n").filter((l) => markerRe.test(l));
			assert.equal(markers.length, 1, "exactly one real marker line");
			assert.equal(markers[0]?.match(markerRe)?.[3], "3");
			assert.ok(!markers[0]?.includes("999"));

			const forgedLine = r.summary
				.split("\n")
				.find((l) => l.includes("mb=" + "0".repeat(40)));
			assert.ok(forgedLine, "forged marker subject present as list item");
			assert.ok(!markerRe.test(forgedLine), "forged marker not an anchored marker line");
			assert.ok(forgedLine.includes("\\<"), "forged < is escaped");
		});

		it("cap: 105 upstream commits lists exactly 100 plus overflow line", () => {
			const repo = setup();
			for (let i = 1; i <= 105; i++) {
				commit(repo, repo.upstreamWork, `upstream commit ${i}`);
			}
			pushUpstream(repo);
			const r = runDrift(repo);
			assert.equal(r.status, 0, r.stderr);
			assert.equal(r.outputs.get("drift-count"), "105");
			assert.equal(listItems(r.summary).length, 100);
			assert.ok(r.summary.includes("Showing first 100 of 105"));
			assert.ok(r.summary.includes("Full compare"));
			assert.ok(r.summary.includes("/compare/"));
		});

		it("through_sha: valid pin counts 2; bad format, missing, and non-ancestor pins fail", () => {
			const repo = setup();
			commit(repo, repo.upstreamWork, "align one");
			const pin = commit(repo, repo.upstreamWork, "align two");
			commit(repo, repo.upstreamWork, "align three");
			pushUpstream(repo);
			const forkSha = commit(repo, repo.fork, "fork side commit");
			pushFork(repo);

			const pinned = runDrift(repo, { THROUGH_SHA: pin });
			assert.equal(pinned.status, 0, pinned.stderr);
			assert.equal(pinned.outputs.get("drift-count"), "2");

			const badFormat = runDrift(repo, { THROUGH_SHA: "../../etc" });
			assert.notEqual(badFormat.status, 0);

			const missing = runDrift(repo, { THROUGH_SHA: "deadbeef".repeat(5) });
			assert.notEqual(missing.status, 0);

			const notAncestor = runDrift(repo, { THROUGH_SHA: forkSha });
			assert.notEqual(notAncestor.status, 0);
		});

		it("injection subject is escaped and never executed", () => {
			const repo = setup();
			const pwned = path.join(repo.root, "pwned");
			commit(repo, repo.upstreamWork, "feat: `rm -rf /` $(touch " + pwned + ")");
			pushUpstream(repo);
			const r = runDrift(repo);
			assert.equal(r.status, 0, r.stderr);
			assert.ok(!fs.existsSync(pwned), "subject command substitution must not run");
			assert.ok(r.summary.includes("\\`rm -rf /\\`"), "backticks escaped in report");
			assert.equal(listItems(r.summary).length, 1);
		});

		it("non-Latin subject survives intact", () => {
			const repo = setup();
			commit(repo, repo.upstreamWork, "日本語のタイトルです");
			pushUpstream(repo);
			const r = runDrift(repo);
			assert.equal(r.status, 0, r.stderr);
			assert.ok(r.summary.includes("日本語のタイトルです"));
			assert.equal(listItems(r.summary).length, 1);
			assert.equal(r.outputs.get("drift-count"), "1");
		});
	},
);
