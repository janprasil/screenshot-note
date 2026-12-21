import { getApplications, getPreferenceValues } from "@raycast/api";
import { execFile } from "node:child_process";
import { join } from "node:path";
import { promisify } from "node:util";
import { compareVersions, environments, Environment, Folder, parseFolders, supportsCLI } from "./cli";

const run = promisify(execFile);

export type AppLookup =
  | { status: "ready"; binary: string; name: string }
  | { status: "missing" | "outdated"; name: string; version?: string };

function environment(): Environment {
  return getPreferenceValues<{ environment?: Environment }>().environment ?? "production";
}

async function version(appPath: string): Promise<string | undefined> {
  // Read Info.plist, never run the app: versions before the CLI capture an area on any launch with arguments.
  const plist = join(appPath, "Contents", "Info.plist");
  try {
    const { stdout } = await run("/usr/bin/plutil", [
      "-extract",
      "CFBundleShortVersionString",
      "raw",
      "-o",
      "-",
      plist,
    ]);
    return stdout.trim() || undefined;
  } catch {
    return undefined;
  }
}

/** The installed app of the chosen environment; with several copies, the newest one. */
export async function findApp(): Promise<AppLookup> {
  const env = environment();
  const { bundleID, name } = environments[env];
  const apps = (await getApplications()).filter((app) => app.bundleId === bundleID);
  if (apps.length === 0) return { status: "missing", name };
  const found = await Promise.all(apps.map(async (app) => ({ app, version: await version(app.path) })));
  found.sort((a, b) => compareVersions(b.version ?? "0", a.version ?? "0"));
  const newest = found[0];
  if (!supportsCLI(env, newest.version)) return { status: "outdated", name, version: newest.version };
  return { status: "ready", binary: join(newest.app.path, "Contents", "MacOS", "ScreenshotNote"), name };
}

/** Never starts the app: it answers from the running app or from the list it saved last. */
export async function listFolders(binary: string): Promise<Folder[]> {
  const { stdout } = await run(binary, ["--list-folders"], { timeout: 10_000 });
  return parseFolders(stdout);
}

/** Runs one action and resolves with its exit code; a screenshot waits for the selection, a recording until it starts. */
export function perform(binary: string, args: string[]): Promise<{ code: number; stderr: string }> {
  return new Promise((resolve) => {
    execFile(binary, args, (error, _stdout, stderr) => {
      if (!error) return resolve({ code: 0, stderr });
      // A number is the exit status; anything else (ENOENT, a signal) means the app could not be run.
      const code = typeof error.code === "number" ? error.code : 69;
      if (code === 69 && !stderr) console.error(error.message);
      // Never show error.message: it repeats the whole command line, title and note included.
      resolve({ code, stderr: stderr || (code === 69 ? "Screenshot Note could not be run" : "") });
    });
  });
}
