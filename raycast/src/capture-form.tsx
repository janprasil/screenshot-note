import {
  Action,
  ActionPanel,
  closeMainWindow,
  Detail,
  Form,
  Icon,
  popToRoot,
  PopToRootType,
  showHUD,
  showToast,
  Toast,
} from "@raycast/api";
import { usePromise } from "@raycast/utils";
import { findApp, listFolders, perform } from "./app";
import {
  buildArgs,
  downloadURL,
  Kind,
  minimumVersion,
  noteLimit,
  outcomeMessage,
  recordingLengths,
  titleLimit,
} from "./cli";

interface Values {
  folder: string;
  seconds: string;
  immediate: boolean;
  title: string;
  note: string;
  saveNow: boolean;
}

const submitTitle: Record<Kind, string> = {
  area: "Capture Area",
  fullscreen: "Capture Full Screen",
  record: "Record Video",
};

function Unavailable(props: { status: "missing" | "outdated"; name: string; version?: string }) {
  const markdown =
    props.status === "missing"
      ? `# ${props.name} is not installed\n\nInstall the app, open it once, then run this command again.`
      : `# Update ${props.name}\n\nThis command needs version ${minimumVersion} or later; version ${props.version ?? "unknown"} is installed. Update the app from its menu or download the latest version.`;
  return (
    <Detail
      markdown={markdown}
      actions={
        <ActionPanel>
          <Action.OpenInBrowser title="Download Screenshot Note" url={downloadURL} />
        </ActionPanel>
      }
    />
  );
}

export function CaptureForm(props: { kind: Kind }) {
  const { kind } = props;
  const app = usePromise(findApp);
  const binary = app.data?.status === "ready" ? app.data.binary : undefined;
  const folders = usePromise(listFolders, [binary ?? ""], {
    execute: binary !== undefined,
    onError: () =>
      void showToast({ style: Toast.Style.Failure, title: "Folders unavailable, using the default folder" }),
  });
  // Render the folder dropdown only once its items exist; storeValue restores a choice only if the item is there.
  const foldersReady = folders.data !== undefined || folders.error !== undefined;

  async function submit(values: Values): Promise<boolean | void> {
    if (!binary) {
      await showToast({ style: Toast.Style.Failure, title: "Screenshot Note is not ready yet" });
      return false;
    }
    const tooLong =
      values.title.trim().length > titleLimit
        ? `The title has more than ${titleLimit} characters`
        : values.note.trim().length > noteLimit
          ? `The note has more than ${noteLimit} characters`
          : undefined;
    if (tooLong) {
      await showToast({ style: Toast.Style.Failure, title: tooLong });
      return false;
    }
    // Close Raycast first, so the window is not in the screenshot and the area selection gets the focus.
    // Suspended, so Raycast does not unload the command (and cancel the capture) while the selection is open.
    await closeMainWindow({ clearRootSearch: true, popToRootType: PopToRootType.Suspended });
    const { code, stderr } = await perform(binary, buildArgs(kind, values));
    const message = outcomeMessage(code, kind, values.saveNow, stderr);
    if (message) await showHUD(message);
    await popToRoot({ clearSearchBar: true });
  }

  if (app.error) {
    return (
      <Detail
        markdown={`# Screenshot Note not found\n\nThe installed apps could not be read: ${app.error.message}`}
        actions={
          <ActionPanel>
            <Action title="Try Again" icon={Icon.ArrowClockwise} onAction={app.revalidate} />
          </ActionPanel>
        }
      />
    );
  }
  if (app.data && app.data.status !== "ready") return <Unavailable {...app.data} />;

  return (
    <Form
      isLoading={app.isLoading || folders.isLoading}
      actions={
        <ActionPanel>
          <Action.SubmitForm
            title={submitTitle[kind]}
            icon={kind === "record" ? Icon.Video : Icon.Camera}
            onSubmit={submit}
          />
        </ActionPanel>
      }
    >
      {foldersReady && (
        <Form.Dropdown id="folder" title="Folder" storeValue info="Applies when a new note starts.">
          <Form.Dropdown.Item value="" title="Default Folder" icon={Icon.Folder} />
          {(folders.data ?? []).map((folder) => (
            <Form.Dropdown.Item key={folder.id} value={folder.id} title={folder.name} icon={Icon.Folder} />
          ))}
        </Form.Dropdown>
      )}
      {kind === "record" && (
        <Form.Dropdown id="seconds" title="Length" storeValue>
          <Form.Dropdown.Item value="" title="Stop Manually" />
          {recordingLengths.map((s) => (
            <Form.Dropdown.Item key={s} value={String(s)} title={`${s} Seconds`} />
          ))}
        </Form.Dropdown>
      )}
      {kind === "record" && (
        <Form.Checkbox id="immediate" label="Skip setup and use the last screen or area" storeValue />
      )}
      <Form.TextField id="title" title="Title" placeholder="Optional" info="Applies to a note without a title." />
      <Form.TextArea id="note" title="Note" placeholder="Optional" />
      <Form.Checkbox
        id="saveNow"
        label="Save right away"
        info="Saves as a new note without opening the editor; a note in progress stays unchanged."
        storeValue
      />
    </Form>
  );
}
