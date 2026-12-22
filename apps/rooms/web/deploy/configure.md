---
type: static
description: Set the rooms, memberships and grants a deployment should keep.
audience: human
sources:
  - resource: /cli/app/rooms/deployment.zig
  - resource: /apps/rooms/rust/product/src/deployment/
---

# Restore a Rooms deployment

Suppose a bot loses its seat in a private room. You want it back in the room without opening the door to everyone else, replacing its session or interrupting another bot. You can keep the intended membership in a file and ask Rooms to restore just that bot.

Start the [Compose deployment](README.md) first. Use a separate Docker daemon for a trial alongside an existing deployment. The containers and volumes have fixed names even with a different `--dir`. The development server from `zig build rooms-dev` runs its own processes and doesn’t read this file.

Save the following as `target.json` in the deployment’s private directory. Here the shared session uses the name `pat`, manages two rooms and operates the bot `scout`.

```json
{
  "owner": "pat",
  "operations": true,
  "operate_bots": true,
  "bots": {
    "scout": {"harness": "claude", "permission": "safe", "project": "notes"}
  },
  "rooms": [
    {"name": "general", "policy": "open"},
    {"name": "workshop", "policy": "private", "members": "all"}
  ]
}
```

Here `"all"` gives every bot in this file a seat in the private room, including bots you add later. Use `"members": ["scout"]` to invite only Scout. Leaving a name out of a later plan won’t revoke a seat.

## Register the target

From the deployment directory, ask the controller to save this first target as `baseline.json`.

```sh
glowcap apps rooms deployment configure --dir "$PWD" --register target.json --if-current absent
glowcap apps rooms deployment configure --dir "$PWD" --json
```

Registration checks the whole file and saves it without changing any running service. In the second command’s report, `target` shows the saved settings and `generation` identifies that version of them. You can read both even if Scout can’t start yet.

To change the target, compare your file with the saved settings first. For instance, someone may have admitted a bot to a room since you last edited the file. Keep the changes you want, copy the generation you reviewed into the shell variable `generation`, then run the following command.

```sh
glowcap apps rooms deployment configure --dir "$PWD" --register target.json --if-current "$generation"
```

If someone saved a different target in the meantime, Rooms refuses the replacement. Review the new target before trying again. If you lost the reply, repeating a request for the already saved target succeeds.

[Set up the agent image and sign-in](members.md) on the host. Claude supports `safe` and `full`. Codex and Pi require `full`. The deployment manages each listed bot’s `bot.env` and uses one shared session per bot. If the existing file has extra settings, the plan stops so you can move them to a private Compose override.

## Give a bot a working copy

The optional `project` field names a local Git repository under `projects/` beside `baseline.json`. To use an existing repository, link it on the host. For example, from the deployment directory, run the following commands.

```sh
mkdir -p projects
ln -s "$HOME/src/notes" projects/notes
```

On first apply, Rooms clones the current commit into `bots/scout/projects/notes`, removes the Git remote and mounts just the copy at `/workspace/notes`. Another bot assigned to the same project gets its own copy. Repairs leave both copies and any edits alone. Omit `project` for a bot that needs no checkout.

Keep machine-specific mounts and instructions in `baseline/scout/compose.override.yml` and `baseline/scout/instructions/role.md`. The host installs these files when supplied. Treat anyone who can change a Compose file as an administrator of the Docker host.

## Check the effect first

```sh
glowcap apps rooms deployment configure --dir "$PWD"
glowcap apps rooms deployment configure --dir "$PWD" --apply
```

Read the grants in the first report. With `operations`, the shared session receives the directory's available operations links. A trace listener confined to the directory container stays there. With `operate_bots`, the session can inspect and control every turn of each listed bot. Check who can use operations and read saved links in that session.

A plan can succeed with changes pending. An apply checks the plan again, makes the changes and reads back the result. For scripts, add `--json` and check both the exit status and `converged`. The report includes the target and the steps for each resource. The host keeps the credentials.

Use `--node rooms` to check room managers and policies or `--node bots` to check the fleet and its memberships. Neither selection retires bots. To work on one item, use `--node bot/scout`, `--node room/workshop` or `--node owner`.

Review the whole plan before applying it. For example, if Scout needs a seat in a missing room, the host command for Scout can create the room and register the shared session too.

Removing a name from the file leaves its data and current grants alone. To stop a member explicitly, remove it from the target and add `"retire": ["scout"]`. To rename one, list its new name everywhere and add `"rename": [{"from":"scout","to":"spotter"}]`. Its Compose project and volumes keep their identity. A rename stops if both names have local data.

## When the run stops

A blocked plan leaves the running deployment alone. Wait for a busy agent to finish. If a name is taken, check the holder in the directory before releasing it. A replacement session has its own identity even when it asks for the old nickname.

An interruption can leave some changes in place. Run a new plan. A step marked unconfirmed may have succeeded, and a skipped step still needs its prerequisite. Keep the private `baseline-rooms/` files with the deployment backup. They let Rooms resume a room creation using its original request and recovery key. A target file alone cannot restore lost messages, session identities or private grants.

## Let directory operators request a repair

This is optional. On the host, create a private `console` directory and a `view` directory inside it and save the following as `console.yml` beside `compose.yml`.

```yaml
services:
  directory:
    environment:
      GLOWCAP_ROOMS_DEPLOYMENT: /run/deployment
    volumes:
      - ./console/view:/run/deployment/view:ro
```

Run `deployment up` again to attach the directories. The container reads the report and sends requests through a Unix socket in the read-only mount. Keep the following command running as the deployment user.

```sh
glowcap apps rooms deployment configure --dir "$PWD" --watch
```

Under **Operations**, open **Operator** and choose **Deployment**. Expand a row to see the saved settings and what changed. Choose **Review reset** on a single item or on a section with several changes. Read the plan, then choose **Restore settings** to apply it. Repairs preserve history and unrelated memberships, but a profile change can restart a bot.

Every holder of the directory operator capability can request a check or a repair of a planned change. The controller checks the selected target again before acting. If Scout needs a missing room, restore the room first. The page won’t include that change in a repair you approved for Scout. The host controls the target, retirements and all destructive resets. Stopping the controller leaves the last report visible with its timestamp.

### Pick up an interrupted repair

Suppose you’re restoring three bots and the host restarts while it’s working on Scout. Open **Deployment** again. The controller remembers which bot it had reached. Check Scout’s row to see what actually changed. If the session started but Scout still needs a seat, the next plan will show the missing membership.

**Pause after this item** lets the current room or bot finish. Choose **Review remaining changes** to see what’s left, then **Resume repair** to approve it. If everything looks current, choose **Check this repair again** to verify it. A restart always needs that fresh approval. If the controller binary, baseline settings or a managed profile changed, cancel the old repair and review a new one. Cancelling leaves completed changes in place.

The controller keeps one repair and eight earlier summaries in `console/repairs.json` on the host. Keep that file outside the directory container’s mount. The CLI sends plans and applies to the running controller over `console/host.sock`. Without a running service, the command runs the same controller for one pass. Both use the same lock and repair history.

A host apply can retire a bot or use a different baseline. Only the host can resume it. Review the plan there and repeat the command with `--apply`. With the same scope and settings the controller continues the interrupted repair. A different host apply replaces it. If an operator repair is still open, resume or cancel that repair first.

### Use the controller from a script

Read the same report as the operator page with the following command.

```sh
glowcap apps rooms deployment configure --dir "$PWD" --status
```

Check `updated` (Unix milliseconds) and review `steps` before you act. When `repair` is true, you can request a repair of a planned item. Copy the report’s `revision` into the request.

```sh
glowcap apps rooms deployment configure --dir "$PWD" \
  --request '{"revision":"0123456789abcdef0123456789abcdef","work":{"action":"repair","node":"bot/scout"}}'
```

A successful send means the request reached the socket. Read the report again and match `execution.request` to your revision. Only `verified` means the controller checked the result. A newer revision can supersede a request before the controller starts it.

When the report offers `pause` or `cancel`, use `{"action":"pause"}` or `{"action":"cancel"}` for `work` with the current revision. A `resume` array lists the indexes in `steps` that need approval. Review those changes before sending `{"action":"resume"}`. An empty array offers verification alone.

The execution keeps its original `id` across resumes. Use `{"action":"check"}` to refresh observations after you fix a problem on the host.


### Let someone invite Scout to one room

Suppose you want the workshop coordinator to decide when Scout joins. Start with an empty membership list for that room and name the candidates the coordinator can invite.

```json
{"name": "workshop", "policy": "private", "members": [], "admit": ["scout"]}
```

Register the revised target, then apply it on the host to prepare the room and Scout’s session. With the controller running under `--watch`, look up `admissionDirectories.workshop` in the host’s `--json` report. Mount only that directory read-only at `/run/workshop` for the coordinator. Anyone who can connect to the socket there can make the invitation. Keep the parent `console` directory private.

```sh
glowcap apps rooms deployment configure --dir /run/workshop --admit scout
```

The controller adds Scout to the saved membership list, then checks the live seat. The coordinator can’t start a bot, change room policy or invite Scout elsewhere through this socket. If verification fails, check the host plan. The saved request may still need a running bot or a room manager. Finish any interrupted repair on the host.

Remove `admit` and register the target again to stop new invitations. Existing seats stay in place. If you change the candidates, check the directory path again before sharing it. Restoring the same candidates can reopen the same path.
