// Pure helpers for the app's command line (docs/CLI.md in the app repo). No Raycast imports, so `npm test` runs them in Node.

export type Environment = "production" | "staging" | "local";
export type Kind = "area" | "fullscreen" | "record";

// Bundle ID and app name of each build (AppEnvironment in the app); the preference titles in package.json match the names.
export const environments: Record<Environment, { bundleID: string; name: string }> = {
  production: { bundleID: "cz.janprasil.screenshotnote", name: "Screenshot Note" },
  staging: { bundleID: "cz.janprasil.screenshotnote.staging", name: "Screenshot Note (Staging)" },
  local: { bundleID: "cz.janprasil.screenshotnote.local", name: "Screenshot Note (Local)" },
};

export const downloadURL = "https://screenshotnote.com/download";
// First release with the CLI. Older versions treat any launch with arguments as an area capture, so never run them.
export const minimumVersion = "4.10.0";
export const titleLimit = 200;
export const noteLimit = 4000;
// Must match RecordingLimits.lengths in the app.
export const recordingLengths = [5, 10, 15, 30, 45, 60];

export interface Folder {
  id: string;
  name: string;
}

export interface Request {
  folder?: string;
  title?: string;
  note?: string;
  saveNow?: boolean;
  seconds?: string;
  immediate?: boolean;
}

/** Negative, zero or positive like a comparator; pre-release suffixes ("4.10.0-rc.1") count as that release. */
export function compareVersions(a: string, b: string): number {
  const parts = (v: string) =>
    v
      .split(/[-+]/)[0]
      .split(".")
      .map((n) => parseInt(n, 10) || 0);
  const [x, y] = [parts(a), parts(b)];
  for (let i = 0; i < Math.max(x.length, y.length); i++) {
    const d = (x[i] ?? 0) - (y[i] ?? 0);
    if (d !== 0) return d;
  }
  return 0;
}

/** Local and staging builds carry a fixed version, so only production is checked. */
export function supportsCLI(environment: Environment, version: string | undefined): boolean {
  return environment !== "production" || (version !== undefined && compareVersions(version, minimumVersion) >= 0);
}

export function buildArgs(kind: Kind, request: Request): string[] {
  const args = kind === "record" ? ["--record"] : ["--capture"];
  if (kind === "fullscreen") args.push("--fullscreen");
  if (kind === "record" && request.seconds) args.push("--seconds", request.seconds);
  if (kind === "record" && request.immediate) args.push("--immediate");
  if (request.folder) args.push("--folder", request.folder);
  const title = request.title?.trim();
  if (title) args.push("--title", title);
  const note = request.note?.trim();
  if (note) args.push("--note", note);
  if (request.saveNow) args.push("--save-now");
  return args;
}

export function parseFolders(stdout: string): Folder[] {
  const value: unknown = JSON.parse(stdout);
  if (!Array.isArray(value)) return [];
  return value.filter((f): f is Folder => typeof f?.id === "string" && typeof f?.name === "string" && f.id.length > 0);
}

/** Text for the HUD after the command ends; undefined means stay silent (the user cancelled). */
export function outcomeMessage(code: number, kind: Kind, saveNow: boolean, stderr: string): string | undefined {
  const detail = stderr
    .trim()
    .split("\n")[0]
    ?.replace(/^screenshot-note:\s*/, "");
  switch (code) {
    case 0:
      if (kind === "record") return "Recording started";
      return saveNow ? "Screenshot saved" : "Screenshot added to the note";
    case 2:
      return undefined;
    case 3:
      return "Screenshot Note is busy with another capture";
    case 4:
      return "The folder no longer exists, choose another one";
    case 5:
      return "Screenshot Note is still starting, try again";
    default:
      return detail || (kind === "record" ? "Recording failed" : "Screenshot failed");
  }
}
