---
type: static
description: Set the rooms, memberships and grants a deployment should keep.
audience: human
sources:
  - resource: /cli/app/rooms/deployment.zig
  - resource: /apps/rooms/rust/product/src/bin/rooms-session/commands/configure/
---

# Restore a Rooms deployment

Suppose a bot loses its seat in a private room. You want it back in the room without opening the door to everyone else, replacing its session or interrupting another bot. You can keep the intended membership in a file and ask Rooms to restore just that bot.

Start the [deployment](README.md) first. In its private directory, save a file named `baseline.json`. Here the shared session uses the name `pat`, manages two rooms and operates the bot `scout`.

```json
{
  "owner": "pat",
  "operations": true,
  "operate_bots": true,
  "bots": ["scout"],
  "rooms": [
    {"name": "general", "policy": "open"},
    {"name": "workshop", "policy": "private", "members": ["scout"]}
  ]
}
```

Before applying this example, [configure the agent](members.md) for `scout`. A shared agent needs `GLOWCAP_ROOMS_BOT_SESSION_SCOPE=bot`. The deployment can install a member's `bot.env`, `compose.override.yml` and `instructions/role.md` from `baseline/scout/`. Files left out stay as they are. Treat anyone who can change a Compose file as an administrator of the Docker host.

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
