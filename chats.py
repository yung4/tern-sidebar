#!/usr/bin/env python3
"""Finds the pull requests, tickets, links and files of each Claude chat, from Claude Code's own files.

links.luau runs this with one PANE:PID:SESSION per chat; PID and SESSION (the last one known) may
be empty. It prints {"chats": {pane: {session, prs, tickets, said_prs, said_tickets, links, files}},
"titles": {ticket: title}}: what the chat worked on, what was only mentioned, links Claude gave and files it made.
The last four are newest first. It only reads the chats, and only what is new since the last time: what it found so far is kept in
~/Library/Caches/tern-sidebar.
"""
import glob
import json
import os
import re
import subprocess
import sys
from datetime import datetime

CLAUDE = os.path.expanduser("~/.claude")
CACHE = os.path.expanduser("~/Library/Caches/tern-sidebar")
STATE = os.path.expanduser("~/Library/Application Support/Tern/daemon.state")
VERSION = 4  # another one reads every chat again

SESSION = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\Z")
TICKET = re.compile(r"[A-Z]+-\d+\Z")
ISSUE = re.compile(
    r'"id":"([0-9a-f-]{36})"(?:,"(?:type|updatedAt|url)":"[^"]*")*,'
    r'"title":"((?:[^"\\]|\\.)*)","identifier":"([A-Z]+-\d+)"'
)
FENCE = re.compile(r"```.*?(?:```|\Z)", re.S)
LINK = re.compile(r"(?:\[([^\]\n]+)\]\()?(https?://[^\s<>\[\]\"'`|{}\\]+)")
PULL = re.compile(r"https://github\.com/([\w.-]+/[\w.-]+)/pull/(\d+)")
SAID_PR = re.compile(r"\b(?:PR|pull request) #?(\d{1,6})\b")
MAYBE_PR = re.compile(r"(?<![\w/&#])#(\d{3,6})\b")  # any number could be something else
NEW_BRANCH = re.compile(
    r"\bgit\b(?: -C (\S+))?[^\n;&|]*? (?:worktree add\b[^\n;&|]*? -[bB]|switch\b[^\n;&|]*? -[cC]|checkout\b[^\n;&|]*? -[bB]) ([\w][\w./-]*)"
)
CD = re.compile(r"\bcd (\S+)")
SAID_TICKET = re.compile(r"\b([A-Z]{2,6}-\d{1,6})\b")
KINDS = r"(?:md|txt|rtf|pdf|html?|csv|tsv|xlsx?|docx?|pptx?|ipynb|sql|png|jpe?g|gif|svg|webp|mp4|mov|webm|mp3|wav|zip|apk)"
MADE = re.compile(r"\." + KINDS + r"\Z", re.I)
PATH = re.compile(r"(?<![\w/.:~-])((?:~|/[\w.@+-]+)/[^\s`\"'<>()\[\]|*:]*\." + KINDS + r")(?![\w/])", re.I)
ARTIFACT = re.compile(r"https://claude\.ai/(?:[\w-]+/)*artifacts?/[\w-]+")
PUBLISHED = re.compile(r"Published (.+?) at (https://claude\.ai/\S+)")
KEEP = 60  # of each kind of mention, and of links and files
# Linear tools that change a ticket. Reading one doesn't make it the chat's work.
EDITS = {"CreateIssue", "UpdateIssue", "PostComment"}


def running():
    """The chat of each running Claude, by process, and every process's children."""
    chats, children = {}, {}
    for path in glob.glob(CLAUDE + "/sessions/*.json"):
        try:
            with open(path) as f:
                entry = json.load(f)
            chats[int(entry["pid"])] = entry["sessionId"]
        except (OSError, ValueError, KeyError, TypeError):
            pass
    out = subprocess.run(["/bin/ps", "-axo", "pid=,ppid="], capture_output=True, text=True).stdout
    for line in out.splitlines():
        pid, parent = map(int, line.split())
        children.setdefault(parent, []).append(pid)
    return chats, children


def sleeping():
    """The chat of each sleeping pane. Tern's state file has its id a little before its snapshot's name."""
    try:
        with open(STATE, "rb") as f:
            state = f.read()
    except OSError:
        return {}
    found, session = {}, None
    for m in re.finditer(rb"claude:([0-9a-f-]{36})|/hibernated/pane-(\d+)-", state):
        if m[1]:
            session = m[1].decode()
        else:
            if session:
                found[m[2].decode()] = session
            session = None
    return found


def text_of(content):
    if isinstance(content, str):
        return content
    return "\n".join(c.get("text") or "" for c in content or [] if isinstance(c, dict))


def add_last(kept, key, value):
    """Puts it at the end, so the newest are last, and drops the oldest."""
    kept.pop(key, None)
    kept[key] = value
    if len(kept) > KEEP:
        del kept[next(iter(kept))]


def read_text(text, seen, links):
    """Notes what a message mentions, and the links in it if it is Claude's."""
    for repo, number in PULL.findall(text):
        add_last(seen["said_prs"], repo + "#" + number, 1)
    for number in SAID_PR.findall(text):
        if not any(key.endswith("#" + number) for key in seen["said_prs"]):
            add_last(seen["said_prs"], "#" + number, 1)
    for number in MAYBE_PR.findall(FENCE.sub("", text)):
        add_last(seen["maybe_prs"], number, 1)
    for ticket in SAID_TICKET.findall(text):
        add_last(seen["said_tickets"], ticket, 1)
    for path in PATH.findall(text):
        path = os.path.expanduser(path)
        if links:
            add_last(seen["said_files"], path, 1)
        elif path not in seen["said_files"]:
            add_last(seen["your_files"], path, 1)
    if not links:
        return
    for title, url in LINK.findall(FENCE.sub("", text)):
        if title and url.count(")") > url.count("("):
            url = url[: url.rindex(")")]  # the end of [title](url)
        url = url.rstrip(".,;:!?*_~)" if "(" not in url else ".,;:!?*_~")
        if "." not in url.split("/")[2] and "localhost" not in url or "..." in url or "\u2026" in url:
            continue  # an example
        if PULL.match(url) or re.match(r"https://linear\.(?:app/[^/]+/(?:issue|review)/|review/)", url):
            continue  # has a group of its own
        title = title.strip("*_` ") if title and not title.startswith("http") else ""
        if ARTIFACT.match(url):
            add_last(seen["artifacts"], url, title or seen["artifacts"].get(url, ""))
            continue
        add_last(seen["links"], url, title or seen["links"].get(url, ""))


def read_command(command, cwd, seen):
    """Notes the branches a command makes, and where."""
    for made in NEW_BRANCH.finditer(command):
        moves = CD.findall(command[: made.start()])
        folder = made[1] or (moves[-1] if moves else "")
        folder = os.path.join(cwd, os.path.expanduser(folder.strip("\"'")))
        add_last(seen["branches"], made[2], folder)


def read_line(line, seen):
    entry = json.loads(line)
    if not seen["start"] and entry.get("timestamp"):
        seen["start"] = datetime.fromisoformat(entry["timestamp"].replace("Z", "+00:00")).timestamp()
    if entry.get("type") == "pr-link":
        repo, number = entry.get("prRepository"), entry.get("prNumber")
        if repo and number and "//github.com/" in entry.get("prUrl", "") and [repo, number] not in seen["prs"]:
            seen["prs"].append([repo, number])
        return
    content = (entry.get("message") or {}).get("content")
    claude = entry.get("type") == "assistant"
    if claude or (entry.get("origin") or {}).get("kind") == "human":
        for text in [content] if isinstance(content, str) else [
            p["text"] for p in content or [] if p.get("type") == "text"
        ]:
            read_text(text, seen, claude)
    for part in content if isinstance(content, list) else []:
        if part.get("type") == "tool_use":
            name = part["name"].split("__")
            if name == ["Bash"]:
                read_command(part["input"].get("command", ""), entry.get("cwd") or "", seen)
            if name == ["Write"] and MADE.search(part["input"].get("file_path", "")):
                add_last(seen["wrote"], part["input"]["file_path"], 1)
            elif name == ["Artifact"]:
                seen["publishing"].append(part["id"])
            if name[0] == "mcp" and name[-1] in EDITS and "linear" in part["name"].lower():
                target = part["input"].get("issue") or part["input"].get("target") or {}
                seen["pending"][part["id"]] = target.get("id", "") if isinstance(target, dict) else ""
        elif part.get("type") == "tool_result":
            text = text_of(part.get("content"))
            if part.get("tool_use_id") in seen["publishing"]:
                seen["publishing"].remove(part["tool_use_id"])
                for path, url in PUBLISHED.findall(text):
                    add_last(seen["artifacts"], url, seen["artifacts"].get(url) or os.path.basename(path))
            made = None
            for uuid, title, ticket in ISSUE.findall(text):
                seen["ids"][uuid] = made = ticket
                try:
                    seen["titles"][ticket] = json.loads('"' + title + '"')
                except ValueError:
                    pass
            target = seen["pending"].pop(part.get("tool_use_id"), None)
            if target is not None and not part.get("is_error"):
                target = target or made
                if target and target not in seen["edited"]:
                    seen["edited"].append(target)


def read_chat(path):
    """What a chat's file holds, reading on from where the last run stopped."""
    kept = os.path.join(CACHE, path.split("/")[-2] + "." + os.path.basename(path))
    seen = None
    try:
        with open(kept) as f:
            seen = json.load(f)
    except (OSError, ValueError):
        pass
    size = os.path.getsize(path)
    if not seen or seen.get("version") != VERSION or seen["at"] > size:
        seen = {"version": VERSION, "at": 0, "prs": [], "edited": [], "pending": {}, "ids": {}, "titles": {},
                "said_prs": {}, "said_tickets": {}, "maybe_prs": {}, "branches": {}, "links": {},
                "start": 0, "wrote": {}, "said_files": {}, "your_files": {}, "artifacts": {}, "publishing": []}
    if seen["at"] == size:
        return seen
    with open(path, "rb") as f:
        f.seek(seen["at"])
        for line in f:
            if not line.endswith(b"\n"):
                break  # still being written
            seen["at"] += len(line)
            if not seen["start"] or b'"Write"' in line or b'"Artifact"' in line or b'"type":"text"' in line or b'"human"' in line or b'"pr-link"' in line or b"inear__" in line or b"git " in line or b"identifier" in line or any(
                p.encode() in line for p in [*seen["pending"], *seen["publishing"]]
            ):
                try:
                    read_line(line, seen)
                except (ValueError, KeyError, TypeError, AttributeError):
                    pass
    os.makedirs(CACHE, exist_ok=True)
    with open(kept + ".new", "w") as f:
        json.dump(seen, f)
    os.replace(kept + ".new", kept)
    return seen


def in_repo(path):
    while len(path) > 1:
        path = os.path.dirname(path)
        if os.path.exists(path + "/.git"):
            return True
    return False


HEADS = {}  # by folder: the repo on GitHub, and its branches that aren't in main


def heads_of(folder):
    if folder not in HEADS:
        def git(*args):
            done = subprocess.run(["/usr/bin/git", "-C", folder, *args], capture_output=True, text=True)
            return done.stdout.strip() if done.returncode == 0 else None

        url = git("config", "--get", "remote.origin.url") or ""
        repo = re.search(r"github\.com[:/]+([\w.-]+/[\w.-]+?)(?:\.git)?$", url)
        heads = None
        for main in ("origin/HEAD", "origin/main", "origin/master", "main", "master"):
            heads = git("for-each-ref", "--format=%(refname:lstrip=2)", "--no-merged=" + main, "refs/heads/")
            if heads is not None:
                break
        HEADS[folder] = (repo[1] if repo else "", set((heads or "").split("\n")))
    return HEADS[folder]


def branches_of(seen):
    """The branches a chat made that are still there, newest first."""
    found = []
    for name, folder in reversed(seen["branches"].items()):
        repo, heads = heads_of(folder) if os.path.isdir(folder) else ("", ())
        if repo and name in heads:
            found.append({"repo": repo, "name": name})
    return found


def files_of(seen):
    """The files a chat made for you, that are still there, newest first."""
    found = {}
    for path in {**seen["wrote"], **seen["said_files"]}:
        if path.startswith((CLAUDE + "/", os.path.realpath(CLAUDE) + "/")):
            continue  # memory and settings
        said = path in seen["said_files"]
        try:
            stat = os.stat(path)
        except OSError:
            continue
        if path in seen["wrote"]:
            fits = said or not re.match(r"(?:/private)?/(?:tmp|var)/", path)
        else:
            # A file you named, or one that was there before, isn't Claude's; nor is one git put there.
            fits = path not in seen["your_files"] and stat.st_birthtime >= seen["start"] > 0 and not in_repo(path)
        if fits:
            found.setdefault(os.path.realpath(path), (stat.st_mtime, path))
    files = [{"path": path} for _, path in sorted(found.values(), reverse=True)]
    return [{"url": url, "title": title} for url, title in reversed(seen["artifacts"].items())] + files


def main():
    chats, children = running()
    asleep = sleeping()
    result, titles = {}, {}
    for arg in sys.argv[1:]:
        pane, pid, session = arg.split(":")
        todo = [int(pid)] if pid else []
        live = None
        while todo and not live:
            at = todo.pop(0)
            live = chats.get(at)
            todo += children.get(at, [])
        session = live or asleep.get(pane) or session
        if not SESSION.match(session):
            continue
        prs, tickets, said_prs, said_tickets, links, files = [], [], {}, {}, {}, []
        maybe_prs, branches = {}, []
        for path in sorted(glob.glob(CLAUDE + "/projects/*/" + session + ".jsonl")):
            seen = read_chat(path)
            prs += [p for p in seen["prs"] if p not in prs]
            for target in seen["edited"]:
                ticket = target if TICKET.match(target) else seen["ids"].get(target)
                if ticket and ticket not in tickets:
                    tickets.append(ticket)
            titles.update(seen["titles"])
            said_prs.update(seen["said_prs"])
            said_tickets.update(seen["said_tickets"])
            maybe_prs.update(seen["maybe_prs"])
            branches += [b for b in branches_of(seen) if b not in branches]
            links.update(seen["links"])
            files += [f for f in files_of(seen) if f not in files]
        result[pane] = {
            "session": session,
            "prs": [{"repo": repo, "number": number} for repo, number in prs],
            "tickets": tickets,
            "said_prs": [
                {"repo": key.split("#")[0], "number": int(key.split("#")[1])} for key in reversed(said_prs)
            ],
            "said_tickets": list(reversed(said_tickets)),
            "maybe_prs": [int(number) for number in reversed(maybe_prs)],
            "branches": branches,
            "links": [{"url": url, "title": title} for url, title in reversed(links.items())],
            "files": files,
        }
    json.dump({"chats": result, "titles": titles}, sys.stdout)


main()
