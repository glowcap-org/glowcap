---
type: static
description: Set the rooms, memberships and grants a deployment should keep.
audience: human
sources:
  - resource: /cli/app/rooms/deployment.zig
  - resource: /cli/app/rooms/deployment/agent_home.zig
  - resource: /cli/app/rooms/deployment/private_tree.zig
  - resource: /cli/app/rooms/deployment/retire.zig
  - resource: /cli/app/rooms/deployment/retained.zig
  - resource: /apps/rooms/rust/product/src/bin/rooms-session/deployment/
---

# Restore a Rooms deployment

Suppose someone removes a private room from a bot’s session. You want it back in the room without opening the door to everyone else, replacing its session or interrupting another bot. You can keep the intended membership in a file and ask Rooms to restore just that bot. If the session still lists a room under that name but Rooms can’t verify its identity, inspect that entry first. Rooms won’t replace it on the strength of a name.

You can try the configuration below with the [host CLI](../../host.md) alone. You need a running [Compose deployment](README.md) to compare it with live services or apply changes.

Save the following as `target.json` in the deployment’s private directory. Here the shared session uses the name `pat`, manages two rooms and operates the bot `scout`.

```json
{
  "owner": "pat",
  "operations": [{"session": "@shared", "capability": "diagnostics"}],
  "bots": {
    "scout": {"state": "running", "harness": "claude", "permission": "safe", "project": "notes", "operators": ["@shared"]}
  },
  "rooms": [
    {"name": "general", "policy": "open"},
    {"name": "workshop", "policy": "private", "manager": "@shared", "members": [{"kind": "bot", "project": "notes"}]}
  ]
}
```

Check who will manage the rooms and who can operate Scout before you save anything on the host.

```sh
glowcap apps rooms deployment validate --explain < target.json
```

This reads only the proposed settings. It works without Docker, even on a machine running another deployment. For a live trial alongside an existing deployment, use a separate Docker daemon. The containers and volumes have fixed names even with a different `--dir`. The development server from `zig build rooms-dev` runs its own processes and doesn’t read this file.

The file names sessions by the keys that survive a rename. `@shared` is the shared session, currently called Pat. `scout` is the bot’s own session. Anyone who can use the shared session’s saved links may be able to inspect diagnostics and control Scout’s turns. Review who has that access before applying the file.

The manager joins the room and holds its management link. If you leave out `manager`, the shared session manages the room. To let Scout manage a room and have Pat join as a member, use `"manager": "scout", "members": ["@shared"]`. A room has one configured manager. Changing it does not revoke an earlier manager’s link.

The workshop rule gives Scout a seat because it runs in the `notes` project. If you add a second bot to that project, the next plan includes it too. Use `"members": ["scout"]` if you want Scout alone, even if it changes projects.

You can mix session keys and rules. For example, to include Scout and any Pi bots working on another project, use this list.

```json
{ "members": ["scout", {"kind": "bot", "project": "archive", "harness": "pi"}] }
```

Both filters must match. Leave out either one to widen the rule. `{"kind":"bot"}` selects every bot marked `running`, the same as the shorthand `"members":"all"`. Use `{"kind":"session"}` to include the shared session too. The manager already joins, and each other session gets at most one seat.

Check **Planned members** in the preview before applying. Rooms uses the profiles in the target. Joining the directory or starting a process outside the deployment won’t grant a seat. Narrowing a rule later won’t evict an existing member.

To give a second session control of Scout, add its bot key to Scout’s `operators` list. A bot cannot operate itself.

Each directory link has its own recipient. Choose `listeners`, `diagnostics`, `operator`, `peering`, `irc` or `trace`. A trace listener confined to the directory container cannot be used by a session. A `diagnostics` link sees the whole Deployment page and changes nothing. That includes private room names, bot projects and who controls each bot. A directory operator can approve deployment repairs, so grant that link only to a session you trust with the whole deployment.

## Register the target

From the deployment directory, ask the controller to save this first target as `baseline.json`.

```sh
glowcap apps rooms deployment configure --dir "$PWD" --register target.json --if-current absent
glowcap apps rooms deployment configure --dir "$PWD" --json
```

The target is a UTF-8 JSON object. Both the input and the file Rooms saves must fit in 1 MiB. Omit optional settings to use their defaults. Rooms rejects unknown fields and duplicate bot keys. Run `glowcap apps rooms deployment validate < target.json` to check the file without contacting the host.

Registration checks the whole file and saves it without changing any running service. In the second command’s report, `target` shows the saved settings and `generation` identifies that version of them. You can read both even if Scout can’t start yet.

Before replacing a target, check which bots the new file leaves out. A full host apply can [permanently remove a managed bot](#permanently-remove-a-bot) after you confirm the plan. You can [give up management](#decide-what-happens-when-you-omit-a-bot) and leave the bot running.

Rooms identifies each room by name and each bot by key. Reordering rooms, members, admission candidates, operators or directory assignments leaves the generation unchanged. Repeated entries are errors. Naming every current member explicitly is different from choosing `"all"`, which also includes future bots.

To change the target, compare your file with the saved settings first. For instance, someone may have admitted a bot to a room since you last edited the file. Keep the changes you want, copy the generation you reviewed into the shell variable `generation`, then run the following command.

```sh
glowcap apps rooms deployment configure --dir "$PWD" --register target.json --if-current "$generation"
```

If someone saved a different target in the meantime, Rooms refuses the replacement. Review the new target before trying again. If you lost the reply, repeating a request for the already saved target succeeds.

[Set up the agent image and sign-in](members.md) on the host. Claude supports `safe` and `full`. Codex and Pi require `full`. The deployment manages each listed bot’s `bot.env` and uses one shared session per bot. If the existing file has extra settings, the plan stops so you can move them to a private Compose override.

Changing the saved target from `safe` to `full` cannot grant a running bot more permission. Rooms checks the running bot and its stored settings before stopping it. To approve that change, wait for the bot to finish its work and [start it once with an explicit permission flag](members.md#look-after-the-members). If the generated `workspace.compose.yml` sets a command, put the flag on that command for this start. Remove the flag once the bot is healthy, then review the plan again.

Removing an assignment stops Rooms from restoring the link or membership. Anyone who already holds a link keeps that access. To retire a bot’s operator link, follow the [bot operator instructions](../../../../docs/rooms/bot.md). Removing one saved copy leaves other copies usable.

### Upgrade a saved target

If your file uses the old `operations` and `operate_bots` switches, copy it to `target.json`. Replace the switches with specific directory links and an `operators` list on each bot you want to control. Review the saved file and your changes together. For a file the new version cannot read, use the SHA-256 digest of the original bytes.

```sh
digest=$(sha256sum baseline.json | cut -d ' ' -f 1)
diff -u baseline.json target.json
glowcap apps rooms deployment configure --dir "$PWD" --register target.json --if-current "file:$digest"
```

If the saved file changes before registration, review it again. The digest works for invalid settings as well as malformed JSON. Rooms refuses to read files over 1 MiB. For an oversized file, stop the controller, set the original aside privately, and register a corrected file with `--if-current absent` before restarting the controller. Registration leaves running sessions alone.

## Choose a starting model and effort

Add `"model": "provider/id"` or `"effort": "high"` to a running bot’s entry, using values your agent offers. Omit either setting to leave that choice to the agent. Applying a target that removes a default clears the stored override when the bot restarts.

The controller checks what the bot started with. The agent checks which values it supports when a session opens. If the agent refuses a default, correct it and apply the bot’s settings again. A member’s saved choice still takes precedence in that session.

## Give a bot a working copy

The optional `project` field names a local Git repository under `projects/` beside `baseline.json`. To use an existing repository, link it on the host. For example, from the deployment directory, run the following commands.

```sh
mkdir -p projects
ln -s "$HOME/src/notes" projects/notes
```

On first apply, Rooms clones the current commit into `bots/scout/projects/notes`, removes the Git remote and mounts just the copy at `/workspace/notes`. Another bot assigned to the same project gets its own copy. Repairs leave both copies and any edits alone. Omit `project` for a bot that needs no checkout.

Keep machine-specific mounts and instructions in `baseline/scout/compose.override.yml` and `baseline/scout/instructions/role.md`. The host installs these files when supplied. Treat anyone who can change a Compose file as an administrator of the Docker host.

## Check a target with OpenTofu

Say you already keep a list of projects in OpenTofu. You want one private room per project. You can have `tofu plan` check the proposed rooms before the host even exists.

Install `glowcap` on the machine that runs OpenTofu. The [external data source](https://search.opentofu.org/provider/opentofu/external/latest/docs/data-sources/external) sends JSON to the validator on stdin. It gets back the same generation Rooms will return when you register those settings. Validation needs no Docker socket, room links or access to the host.

```hcl
terraform {
  required_providers {
    external = {
      source  = "opentofu/external"
      version = "~> 2.4"
    }
  }
}

variable "projects" {
  type    = set(string)
  default = ["notes", "workshop"]
}

locals {
  target = {
    owner = "pat"
    rooms = [for name in var.projects : { name = name, policy = "private" }]
  }
}

data "external" "rooms" {
  program = ["glowcap", "apps", "rooms", "deployment", "validate", "--external"]
  query   = { target = jsonencode(local.target) }
}

output "rooms_target" {
  value = local.target
}

output "rooms_generation" {
  value = data.external.rooms.result.generation
}
```

Keep credentials and capability links out of the target. OpenTofu stores the query and outputs in state. Review the provider version and commit the lock file from `tofu init`. When the target depends on something OpenTofu has yet to create, it may defer validation until apply.

After `tofu apply`, export the target to a new private file. For a quick check, try the same validator directly. Its generation should match the OpenTofu output.

```sh
umask 077
tofu output -json rooms_target > rooms-target.json
tofu output -raw rooms_generation
glowcap apps rooms deployment validate < rooms-target.json
```

### Apply the reviewed settings on the host

[Compare the file with the saved target](#register-the-target). Set `generation` to the version you compared, or `absent` on first use. This example uses `jq` to capture the new generation.

```sh
umask 077
reply=$(glowcap apps rooms deployment configure --dir "$PWD" --json \
  --register rooms-target.json --if-current "$generation") &&
registered=$(printf '%s' "$reply" | jq -er '.generation') &&
glowcap apps rooms deployment configure --dir "$PWD" --if-current "$registered" --json > rooms-plan.json &&
jq '{target, conditions, execution, confirm}' rooms-plan.json
```

Read the plan before continuing. The generation identifies the settings you saved. The confirmation digest also covers the scope and the resources Rooms found on this host. For example, if a bot issues a new link after you review its removal, the generation stays the same but the approval expires.

When the plan shows the changes you want, apply it on the same host. If `converged` is true, there’s nothing to approve.

```sh
digest=$(jq -er 'select(.ok and .execution.format == "rooms.execution.v1") | .confirm' rooms-plan.json) &&
glowcap apps rooms deployment configure --dir "$PWD" --apply --confirm "$digest" --json
```

Keep the file private. It names projects, working copies and access IDs. An automation can read `execution.actions` in order and use each `resource` to look up the corresponding `conditions` entry. A `destroy` action includes the rooms, grants, volumes and working copies it affects. Rooms reconstructs the plan under the deployment lock. Editing the file cannot change what it executes.

Let Rooms manage its own containers and volumes. Removing a project from the list leaves its room intact. Before destroying a host, [retire memberships and grants](#leave-rooms-and-end-access) that need its live sessions.

## Check the effect first

```sh
glowcap apps rooms deployment configure --dir "$PWD"
glowcap apps rooms deployment configure --dir "$PWD" --apply
```

Check each recipient in the first report. Plain `--apply` uses the current state and refuses a plan with pending deletions. To apply exactly the plan you reviewed, add `--confirm` with the digest it printed. Keep the same scope for both commands.

To inspect one assignment, pass its key to `--node`. For example, `operation/@shared/diagnostics` selects Pat’s diagnostics link, `control/scout/@shared` selects Pat’s control of Scout and `seat/scout/workshop` selects Scout’s membership. Use `--node memberships` to check seats or `--node access` for directory and bot operator links. A link repair waits for its prerequisites. It cannot start a bot on its own.

A plan can succeed with changes pending. An apply checks the plan again, makes the changes and reads back the result. For scripts, add `--json` and check both the exit status and `converged`. With `--node`, the report names the selection in `node` and `converged` covers just that selection and its prerequisites. Omit `--node` to check the whole deployment.

If Scout manages the workshop, you can prepare its session before the room exists. Preview `--node session/scout` and add `--apply` to proceed. Updating files can stop Scout. Session preparation never starts the agent.

On the **Deployment** page under **Operator**, look at **Changes to review**. Prepare Scout under **Bot sessions needing attention**, restore the workshop under **Rooms**, then start Scout under **Bots**. On the host, `--node bot/scout --apply` can handle all three steps together when the room is new. If Scout’s session reveals an existing room, Rooms stops before joining it or recovering management. Preview the same node again and review the room it found.

Use `--node rooms` to check room managers and policies or `--node bots` to check the fleet and its memberships. Only a full host apply stops bots marked `stopped`. To work on one item, use `--node bot/scout`, `--node room/workshop` or `--node owner`.

Review the whole plan before applying it. For example, if Scout needs a seat in a missing room, the host command for Scout can create the room and register the shared session too.

### Change a nickname or stop a bot

The key `scout` identifies the bot’s files, Compose project and memberships. To change the name people see, keep that key and add `"nickname": "spotter"` to its settings. Use `scout` in room lists, admission requests and CLI selectors. An ordinary apply keeps the same session and volumes.

Before you omit, stop or remove Scout, reassign any rooms it manages. Take the new manager out of the room’s explicit `members` and `admit` lists. Remove Scout from those lists, from `operations` and from other bots’ `operators` lists. You can leave `"members": "all"` as it is.

To stop Scout, replace its settings with `"scout": {"state": "stopped"}`. A full host apply stops the agent and its session while preserving their data. Restore the running profile and its assignments to bring them back.

### Decide what happens when you omit a bot

Suppose you remove Scout from the target. Should Rooms delete Scout’s working copy, or does someone else look after it now?

In **Operator → Deployment**, open the bot’s row under **Bots** and look at **If omitted**. On the host, run `glowcap apps rooms deployment configure --dir "$PWD"`. The plan labels each running bot as managed or unmanaged. In JSON, read `conditions["bot/scout"].managed` or, for a stopped bot, `conditions["stop/scout"].managed`.

Rooms manages the projects it creates while applying the target. If you leave one out of a later target, the next full plan asks you to approve permanent removal. A bot you created independently or before this feature stays unmanaged until you adopt it. Either way, while Scout is in the file, Rooms applies its settings. Omitting a room, membership or permission does not delete the room, expel a member or revoke a link.

To take responsibility for an existing Scout, include it in the target as running or stopped. Preview adoption, check the project identity, then repeat the command with the digest from the preview.

```sh
glowcap apps rooms deployment configure --dir "$PWD" --adopt scout
glowcap apps rooms deployment configure --dir "$PWD" --adopt scout --confirm "$digest"
```

To hand Scout off, use the following pair instead. You can still do this if you already left Scout out of the target and found a deletion in the plan. Review a new plan afterwards.

```sh
glowcap apps rooms deployment configure --dir "$PWD" --unmanage scout
glowcap apps rooms deployment configure --dir "$PWD" --unmanage scout --confirm "$digest"
```

Neither command stops Scout or changes anyone’s access. A whole-deployment reset still covers unmanaged projects in its preview. The management inbox `bot-admin` is exempt from adoption and removal.

Rooms keeps project identities in the deployment’s private `managed.json`. Keep it with the deployment when restoring a backup. If the file is missing, Rooms assumes no ownership. If the host stopped between creating the project and recording it, verify the project and use `--adopt` to finish. If a different project takes Scout’s key, review the old record with `--unmanage` before deciding whether to adopt the replacement.

### Permanently remove a bot

Removal erases the bot’s identity, private volumes and entire `bots/scout/` directory, including its sign-in and any edits in `projects/`. [Back up what you need](backup.md) first. If you want to keep the session or working copy, use `stopped`.

[Update Scout’s assignments](#change-a-nickname-or-stop-a-bot), delete the managed bot’s entry from `bots` and [register the revised target](#register-the-target). To delete an unmanaged bot directly, use `"scout": {"state": "removed"}` for this apply and drop that entry after verification. Keep Scout’s session online and let the agent finish its work. You can’t remove the management inbox `bot-admin` this way.

If Scout managed a room, verify that its successor can manage it. [Open Scout’s session in a private window](members.md#work-privately) and choose **Discard room manager link** on each transferred room. Rooms blocks removal while Scout holds one of those links.

```sh
glowcap apps rooms deployment configure --dir "$PWD"
```

Read **Bots to permanently remove** alongside the rest of the plan. One approval covers every change shown, including every bot listed for removal. Check who will lose access and which working copies you’ll lose. Set `digest` to the value printed by that preview.

```sh
glowcap apps rooms deployment configure --dir "$PWD" --apply --confirm "$digest"
```

Rooms verifies the other changes first. Then it stops Scout’s agent, leaves the rooms in the plan and revokes the access Scout issued. Backups and access issued by other sessions survive.

Someone could still get a new link just as Scout shuts down. Before deleting anything, Rooms checks the stopped session’s own volume in a container with no network access. If the check fails, Scout stays offline and keeps its data.

#### If removal stops

Docker can leave folders owned by root under `bots/scout/agent-home`. Rooms can remove an empty mount target from a writable parent. A folder with even one file inside needs write and search permission so Rooms can empty it.

On a Linux host, run `find bots/scout -xdev -type d ! -uid "$(id -u)" -ls` from the deployment directory. If removal already moved Scout to `bots/.deleting-scout`, inspect that directory instead. Verify each path belongs to Scout before asking the host administrator to restore access. Leave mounted accounts and shared files alone.

Run `configure` again to see what remains. Completed changes stand. If Scout’s session still has a room or an active grant, restart just the session and [review its access](#leave-rooms-and-end-access).

```sh
glowcap apps rooms deployment bots init --dir "$PWD" --locator http://directory:8080/locator scout
glowcap apps rooms deployment configure --dir "$PWD" --release scout
```

If a caller left an operation unfinished, have that caller recover or release the result. For a missing departure acknowledgment, [resume the departure](#resume-an-interrupted-release). If you have no receipt, check with the room manager. A local check can’t account for a membership that no longer appears in Scout’s records.

Use the same Rooms image for the deployment and Scout’s session. An older image, a custom start command or a mount that replaces the session’s files can prevent verification. If the volume itself is missing, restore it before starting Scout. If you only ran `bots init scout` without a room or locator, there was never a volume to restore. Review the files with `configure --dir "$PWD" --remove scout` instead. Rooms can’t distinguish that unused directory from one whose volume was lost.

#### Leave rooms and end access

Use this separate recovery command if you need to release a bot’s access while keeping its files.

Preview the rooms Scout will leave and the access it issued.

```sh
glowcap apps rooms deployment configure --dir "$PWD" --release scout
```

If the preview stops because a grant has no verified local control, inspect it with `glowcap apps rooms deployment bots session --dir "$PWD" scout -- access list`. Only someone holding its management link can revoke it. Resolve the grant and repeat the preview.

Check every room and access ID. Revoking an access ends it for everyone who has a copy of that link, including the bot itself.

To proceed, set `release_digest` to the value from that preview.

```sh
glowcap apps rooms deployment configure --dir "$PWD" --release scout --confirm "$release_digest"
```

Confirmation stops Scout’s agent so it can’t take new work. The session stays online to collect each room’s acknowledgment and revoke access.

A grant from another issuer still belongs to that issuer. For instance, if someone gave Scout a link to their own session, they’ll need to revoke it there. People who saved Scout under **Your bots** can remove the saved link themselves.

#### Resume an interrupted release

Run `--release scout` again without `--confirm`. If the preview shows an interrupted departure, confirmation covers only that request. Once the room acknowledges the departure, run `--release scout` again to see the remaining rooms and grants.

If the session has neither the receipt nor the membership, Rooms can’t tell whether Scout left. Keep `bots/scout/release.json` in place and ask the room manager to check the roster.

Wait for the manager to confirm Scout is off the roster. Then stop the controller and move `bots/scout/release.json` to a private location outside the deployment. Restart the controller and preview the release again.

#### Erase local data

Use this local-only recovery command if the original session is unavailable and you accept losing its authority. You can do this with Scout offline. If you skip release, you may lose the only ability to leave a remote room or revoke a grant. Confirming deletion with an unresolved departure also discards its receipt.

```sh
glowcap apps rooms deployment configure --dir "$PWD" --remove scout
```

Check the project, volumes and local files. If another service mounts anything inside the bot’s directory, disconnect it first. Rooms can check Docker volume ownership, but it can’t identify every reader of a host folder. If a custom Compose override blocks removal, [inspect the member on the host](members.md#delete-a-member-on-the-host) before changing any mounts. If you recognize everything and want to erase it, put the preview’s digest in `digest` and confirm on the host.

```sh
glowcap apps rooms deployment configure --dir "$PWD" --remove scout --confirm "$digest"
```

If the command stops partway through, repeat the preview and review what remains before confirming again. If deletion finished but the host still has a management record, the full plan shows `forget`. Run a full apply to clear that record. Once the CLI lists Scout under **Confirmed absent**, you can omit the key from the next target. In **Operator → Deployment**, look for the bot under **Bots**, where its row says **Permanent removal**. Only the host can confirm deletion.

Source repositories, files in `baseline/scout/` and other sessions’ histories stay where they are. Disconnect the old [invitation mount](#let-someone-invite-scout-to-one-room) from the coordinator. Reusing Scout’s key won’t reactivate it.

#### Check older copies

An earlier reset may have left sign-ins and working copies in `retained/`. Select one directory by its full project ID, including the random suffix. Check its path and size, then repeat the command with `--confirm` and the digest it printed. If a checkout contains links, inspect and move it out before retrying.

```sh
glowcap apps rooms deployment retire-copy --dir "$PWD" --project "$project_id"
```

A [deployment backup](backup.md#delete-one-backup) can restore old credentials for multiple bots. Deleting a backup requires its own preview and confirmation.

## Rebuild from the saved target

Use a full reset when you want a new deployment on this host. Everyone loses their existing Rooms sessions and grants. Messages and room history on this deployment are lost. Copies held by peers or in backups are outside its control. [Back up the deployment](backup.md) first if you might need that data.

Only the host can request a reset. Preview it while both the directory and the shared session are running. Rooms checks each data volume against the service that uses it. After an interrupted reset, the controller can also verify a detached volume against the record it saved before stopping the services.

```sh
glowcap apps rooms deployment configure --dir "$PWD" --reset
```

Check the list of members and volumes, including bots that aren’t in the file. The controller checks the Compose mounts and refuses external or shared state volumes. If the target, inventory, Compose settings or source commits change, preview the reset again. To proceed, copy the digest from the preview into the command below.

```sh
glowcap apps rooms deployment configure --dir "$PWD" --reset --confirm "$digest"
```

Rooms removes the selected containers, their Rooms data volumes, saved bot links and room recovery records. It starts a new directory and shared session, then applies the saved configuration. Only the configured running bots return. Issue new access links and reconnect any room grant mounts.

The host keeps its configuration, source repositories and credentials. Each previous member’s local files, including edited working copies, move to `retained/<compose-project>/`. A returning bot reuses its agent home and gets a new checkout. Keep the retained directory private.

If you lose the reply, check `configure --status` before doing anything else. If it reports an interrupted teardown, run `configure --reset` again. Review what remains and check the bot keys listed for agent home reuse before confirming. Rooms can finish moving a bot’s files even if the host stopped between moving its project and returning its sign-in directory. If it finds two copies of a home or a different directory at the same path, it stops. Keep both copies private and inspect them before retrying.

Ordinary repairs stay blocked until teardown finishes. If the base fails to start after teardown, correct the host problem, run `deployment up` and use `configure --apply` to finish. During recovery, `deployment up` uses the image selected for the reset. Rooms refuses a different image or another reset until a full `configure --apply` verifies the replacement.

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

Under **Operations**, open **Operator** and choose **Deployment**. If the workshop is blocked, expand the list under **#workshop** to see which bots and memberships depend on it. Each row under **Rooms** and **Bots** shows its main settings. Open one to see who is meant to join or operate it, and any membership or link that isn’t ready.

Under **Changes to review**, choose **Review** for one item or **Review all** for a group. Check the names and changes, then choose **Approve**. **Saved settings** shows what each room or bot is set to. A bot repair can restart the bot and join rooms. Granting someone control of the bot takes a separate approval under **Session access**.

Anyone with a directory `diagnostics` link can read this page. Approving a repair takes the directory operator capability. The controller checks the selected resources again before acting. If Scout needs a missing room, restore the room first. Approving a repair for Scout alone won’t create a room.

Only the host can replace the target, stop or remove a bot through configuration, or reset the deployment. **Change the configuration**, at the foot of the page, gives the host the commands for changing the target. A room coordinator can invite an approved candidate to their room.

### When a repair stops

If the controller stops, the page keeps the last report and shows when it was checked. Restart the controller with `--watch` to get a fresh plan.

Suppose you’re restoring three bots and the host restarts while it’s working on Scout. Open **Deployment** again. Rooms checks each session, room and seat. If Scout has a session but still needs an invitation, the plan shows the missing seat. Review the remaining changes and approve them again.

Choose **Withdraw approval** to stop before the next resource. The current change can finish. Earlier changes stay in place. Approval expires when the controller restarts or finishes the request.

An unknown outcome means that the controller lost confirmation. Check the affected resource before trying again. For example, Rooms keeps the original room creation request and recovery key so it can check what happened without creating a second room.

### Use the controller from a script

Use `--status` for a short report with the time since the last check. Add `--json` to read the saved report from a script.

```sh
glowcap apps rooms deployment configure --dir "$PWD" --status --json
```

Check the `format` before using a report. A fresh host plan and the review on the **Deployment** page answer different questions.

| Command | Format | What the result covers |
| --- | --- | --- |
| `configure --json` | `rooms.plan.v1` | The host’s observations for the selected work. Keep this report private. It can contain paths to admission sockets. |
| `configure --status --json` | `rooms.review.v2` | The last review published by the controller, including any changes an operator can approve. |

Update the controller, directory and web app together. In `rooms.review.v2` the target can contain membership rules. Each `seat/SESSION/ROOM` condition identifies a session selected by the controller. Older clients cannot review this format.

During recovery you may get only a reset notice. If the format is missing or unfamiliar, display the summary and stop. A review with `target: null` has no work to approve. You can still withdraw an active repair.

A `generation` identifies the saved settings. Use it with `--if-current`. A `revision` identifies a single review. A fresh check may produce a different revision even when the settings are unchanged. Treat both values as opaque.

Check `updated` (Unix milliseconds) before relying on `conditions`. Scout’s `bot/scout` row covers its session, room memberships and process. The `needs` list names prerequisites that still need attention. Run `configure --json` on the host to see each session and seat separately.

If `offers["bot/scout"]` is true, you can approve the changes shown for Scout. Substitute the report’s `revision` below. That approval expires when the controller publishes another plan.

```sh
glowcap apps rooms deployment configure --dir "$PWD" \
  --request '{"revision":"0123456789abcdef0123456789abcdef","work":{"action":"approve","node":"bot/scout"}}'
```

A successful send means the request reached the socket. In `receipts`, look for an entry whose `request` matches the revision you approved and whose `node` matches your selection. Only `verified: true` confirms the repair. A repair can be verified while `converged` is still false. The controller checks the rest of the deployment before reporting that everything is current.

The controller keeps the last eight results in memory until it restarts or resets the deployment. If yours is missing, check the current plan before sending another request.

While a repair runs, `active.request` identifies the original review and `active.node` names the selected item or section. Check both before withdrawing. Two operators may have selected different items from the same review. To withdraw, use the running report’s `revision` with `{"action":"withdraw"}` as the work.

### Let someone invite Scout to one room

Suppose you want the workshop coordinator to decide when Scout joins. Start with an empty membership list for that room and name the candidates the coordinator can invite.

```json
{"name": "workshop", "policy": "private", "members": [], "admit": ["scout"]}
```

Register the revised target, then apply it on the host to prepare the room and Scout’s session. With the controller running under `--watch`, look up `admissionDirectories.workshop` in the host’s `--json` report. Mount only that directory read-only at `/run/workshop` for the coordinator. Anyone who can connect to the socket there can make the invitation. Keep the parent `console` directory private.

```sh
glowcap apps rooms deployment configure --dir /run/workshop --admit scout
```

If the command reports that the controller is busy, it hasn’t sent the invitation. Try again after the current check or repair finishes. If the reply was interrupted, check the host plan first. Scout may already be on the list.

If a rule already includes Scout, the controller checks the live seat without changing the rule. Otherwise it saves Scout’s key in the membership list first. The coordinator can’t start a bot, change room policy or invite Scout elsewhere through this socket. If verification fails, check the host plan. The saved request may still need a running bot or a room manager. After fixing the prerequisite, request the seat again.

Remove `admit` and register the target again to stop new invitations. Existing seats stay in place. Changing the manager or the set of candidates retires that room’s socket. Mount the new directory for anyone who should still be able to invite them. Restoring the same candidates later won’t reopen an old mount.
