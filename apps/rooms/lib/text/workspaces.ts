// What choosing, resuming and deleting a saved workspace says. It loads with
// the choices.

export const savedWorkspaceHint = "Resume a workspace with its rooms, messages and access.";
export const savedWorkspacesHint = "Each workspace keeps its own rooms and access.";
export const resumeWorkspace = "Resume workspace";
export const selectedWorkspaceRemoved = "The selected workspace was removed. You can choose another.";
/** Deleting one saved workspace, asked on its row. */
export const workspaceDeleteAsk = (name: string) => `Delete ${name}…`;
export const workspaceDeleteSay =
	"Delete this workspace and its saved access from this browser? Shared browser history and copies on other devices or servers stay.";
export const workspaceDeleteCommit = "Delete workspace";
export const workspaceDeleteBlocked = "Deletion is waiting for the browser. Close the other tab using this workspace.";
export const browseWorkspaces = "Choose workspace…";
