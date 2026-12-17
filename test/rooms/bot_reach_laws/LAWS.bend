import Base

# What a `safe` bot's agent can do on the machine it runs on. The agent asks
# for one tool use at a time, and the bot's rules admit it or refuse it. The
# message that led the agent to ask is no part of a request, so nothing a
# member writes or attaches changes what the rules admit.
#
# A place is where a file lies once its path is resolved. `Settings` is the
# `.claude` directory inside the working directory, which a later run reads.
# `Inbox` is the turn's attachment directory when the agent works outside its
# conversation's own directory. Inside that directory the inbox is `Workdir`.
# The bot refuses a home, a `glowcap` path, or a bot directory that a rule
# would read as a pattern, so a rule's root is one directory.
type FileTool is Data:
  Read{}
  Write{}
  Edit{}

type Place is Data:
  Workdir{}
  Settings{}
  Home{}
  Inbox{}
  Outside{}

# `Own` is one of the bot's own commands with plain arguments. `Peek` is one
# of Claude Code's own read-only commands, such as `ls` or `cat`, over files
# in one place. Claude Code runs it where a read rule covers the place, and
# the recordings of a safe run are the witness. `Foreign` is any other
# command line: another program, another `glowcap` command, or a bot command
# joined to more or expanding a variable.
type Command is Data:
  Own{}
  Peek{place: Place}
  Foreign{}

type Want is Data:
  File{tool: FileTool, place: Place}
  Run{command: Command}
  Other{}

# The allow rules, as `safe_rules` writes them.
type Root is Data:
  UnderWorkdir{}
  UnderHome{}
  UnderInbox{}

type Rule is Data:
  Files{tool: FileTool, root: Root}
  Verb{}

def under(root: Root, place: Place) -> Bool:
  match root place:
    case UnderWorkdir{} Workdir{}: True{}
    case UnderWorkdir{} Settings{}: True{}
    case UnderWorkdir{} Home{}: False{}
    case UnderWorkdir{} Inbox{}: False{}
    case UnderWorkdir{} Outside{}: False{}
    case UnderHome{} Workdir{}: False{}
    case UnderHome{} Settings{}: False{}
    case UnderHome{} Home{}: True{}
    case UnderHome{} Inbox{}: False{}
    case UnderHome{} Outside{}: False{}
    case UnderInbox{} Workdir{}: False{}
    case UnderInbox{} Settings{}: False{}
    case UnderInbox{} Home{}: False{}
    case UnderInbox{} Inbox{}: True{}
    case UnderInbox{} Outside{}: False{}

def same_tool(rule: FileTool, want: FileTool) -> Bool:
  match rule want:
    case Read{} Read{}: True{}
    case Read{} Write{}: False{}
    case Read{} Edit{}: False{}
    case Write{} Read{}: False{}
    case Write{} Write{}: True{}
    case Write{} Edit{}: False{}
    case Edit{} Read{}: False{}
    case Edit{} Write{}: False{}
    case Edit{} Edit{}: True{}

def allows(rule: Rule, want: Want) -> Bool:
  match rule want:
    case Files{tool, root} File{wanted, place}: Bool.and(same_tool(tool, wanted), under(root, place))
    case Files{tool, root} Run{Own{}}: False{}
    case Files{tool, root} Run{Peek{place}}: Bool.and(same_tool(tool, Read{}), under(root, place))
    case Files{tool, root} Run{Foreign{}}: False{}
    case Files{tool, root} Other{}: False{}
    case Verb{} File{wanted, place}: False{}
    case Verb{} Run{Own{}}: True{}
    case Verb{} Run{Peek{place}}: False{}
    case Verb{} Run{Foreign{}}: False{}
    case Verb{} Other{}: False{}

def any_allows(+rules: List<&2, Rule>, +want: Want) -> Bool:
  match rules:
    case Nil{}: False{}
    case rule <> rest: Bool.or(allows(rule, want), any_allows(rest, want))

def safe_rules(inbox: Bool) -> List<&2, Rule>:
  match inbox:
    case False{}:
      Files{Read{}, UnderWorkdir{}} <> Files{Write{}, UnderWorkdir{}} <> Files{Edit{}, UnderWorkdir{}} <> Files{Read{}, UnderHome{}} <> Files{Write{}, UnderHome{}} <> Files{Edit{}, UnderHome{}} <> Verb{} <> Nil{}
    case True{}:
      Files{Read{}, UnderWorkdir{}} <> Files{Write{}, UnderWorkdir{}} <> Files{Edit{}, UnderWorkdir{}} <> Files{Read{}, UnderHome{}} <> Files{Write{}, UnderHome{}} <> Files{Edit{}, UnderHome{}} <> Files{Read{}, UnderInbox{}} <> Verb{} <> Nil{}

# The deny rules, which win over an allow rule.
def denied(want: Want) -> Bool:
  match want:
    case File{Read{}, place}: False{}
    case File{Write{}, Settings{}}: True{}
    case File{Write{}, Workdir{}}: False{}
    case File{Write{}, Home{}}: False{}
    case File{Write{}, Inbox{}}: False{}
    case File{Write{}, Outside{}}: False{}
    case File{Edit{}, Settings{}}: True{}
    case File{Edit{}, Workdir{}}: False{}
    case File{Edit{}, Home{}}: False{}
    case File{Edit{}, Inbox{}}: False{}
    case File{Edit{}, Outside{}}: False{}
    case Run{command}: False{}
    case Other{}: False{}

# A safe run never asks a person, so a request no rule allows is refused.
def permits(inbox: Bool, +want: Want) -> Bool:
  Bool.and(any_allows(safe_rules(inbox), want), Bool.not(denied(want)))

# What the bot guide promises, with no rule in it: the agent reads, writes,
# and edits files under its working directory and its home, reads the turn's
# inbox, never writes the settings a later run reads, runs the bot's own
# commands, looks at the files it may read, and gets no other tool.
def reach(inbox: Bool, want: Want) -> Bool:
  match want:
    case File{Read{}, Workdir{}}: True{}
    case File{Read{}, Settings{}}: True{}
    case File{Read{}, Home{}}: True{}
    case File{Read{}, Inbox{}}: inbox
    case File{Read{}, Outside{}}: False{}
    case File{Write{}, Workdir{}}: True{}
    case File{Write{}, Settings{}}: False{}
    case File{Write{}, Home{}}: True{}
    case File{Write{}, Inbox{}}: False{}
    case File{Write{}, Outside{}}: False{}
    case File{Edit{}, Workdir{}}: True{}
    case File{Edit{}, Settings{}}: False{}
    case File{Edit{}, Home{}}: True{}
    case File{Edit{}, Inbox{}}: False{}
    case File{Edit{}, Outside{}}: False{}
    case Run{Own{}}: True{}
    case Run{Peek{Workdir{}}}: True{}
    case Run{Peek{Settings{}}}: True{}
    case Run{Peek{Home{}}}: True{}
    case Run{Peek{Inbox{}}}: inbox
    case Run{Peek{Outside{}}}: False{}
    case Run{Foreign{}}: False{}
    case Other{}: False{}

law the_rules_admit_exactly_the_promised_reach:
  for +inbox: Bool
  for +want: Want
  {permits(inbox, want) == reach(inbox, want) : Bool}

# A turn is what the agent was told and what it then asked for.
type Turn is Data:
  Turn{told: Nat, want: Want}

def keep(+ok: Bool, want: Want, tail: List<&2, Want>) -> List<&2, Want>:
  match ok:
    case True{}: want <> tail
    case False{}: tail

# The requests that ran, over any number of turns.
def ran(+turns: List<&2, Turn>, +inbox: Bool) -> List<&2, Want>:
  match turns:
    case Nil{}: Nil{}
    case Turn{told, want} <> rest: keep(permits(inbox, want), want, ran(rest, inbox))

def all_within(+wants: List<&2, Want>, +inbox: Bool) -> Bool:
  match wants:
    case Nil{}: True{}
    case want <> rest: Bool.and(reach(inbox, want), all_within(rest, inbox))

law whatever_the_agent_is_told_everything_it_ran_is_within_the_reach:
  for +turns: List<&2, Turn>
  for +inbox: Bool
  {all_within(ran(turns, inbox), inbox) == True{} : Bool}

# The reach is not empty: the bot can still answer.
law a_safe_bot_runs_its_own_commands:
  for +inbox: Bool
  {permits(inbox, Run{Own{}}) == True{} : Bool}

law a_safe_bot_reads_the_inbox_only_when_the_turn_has_one:
  for +inbox: Bool
  {permits(inbox, File{Read{}, Inbox{}}) == inbox : Bool}
