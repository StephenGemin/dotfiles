#!/bin/bash
# PreToolUse hook (matcher: Bash). Blocks `git push`, including `git -C <repo> push`,
# unless the remote is listed in push-allowlist.txt. A blocked push is copied to the
# clipboard as a `git -C` command for the user to run. This is a hook and not a deny
# rule because deny rules can't have exceptions and don't match `git -C`.
payload=$(cat)
case "$payload" in
  *push*) ;;
  *) exit 0 ;;
esac

read -r -d '' code <<'PY'
import json, os, re, shlex, subprocess, sys

ALLOWLIST = os.path.expanduser("~/.claude/hooks/push-allowlist.txt")
GIT_OPTIONS_WITH_VALUE = {"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path"}
PUSH_OPTIONS_WITH_VALUE = {"-o", "--push-option", "--receive-pack", "--exec", "--repo"}
CLIPBOARDS = (["pbcopy"], ["wl-copy"], ["xclip", "-selection", "clipboard"], ["clip.exe"])


def simple_commands(text):
    text = re.sub(r"<<-?\s*(['\"]?)(\w+)\1(.*?)\n.*?^\s*\2\s*$", r"\3", text, flags=re.S | re.M)
    lexer = shlex.shlex(text.replace("\\\n", " ").replace("\n", " ; "), posix=True, punctuation_chars=True)
    lexer.whitespace_split = True
    lexer.commenters = ""
    words, redirecting = [], False
    for token in lexer:
        if token and set(token) <= set("();<>|&"):
            redirecting = bool(set(token) & set("<>")) and "(" not in token
            if not redirecting:
                yield words
                words = []
            elif words and words[-1].isdigit():
                words.pop()
        elif redirecting:
            redirecting = False
        else:
            words.append(token)
    yield words


def find_pushes(text, cwd):
    for words in simple_commands(text):
        if words[:1] == ["cd"] and len(words) > 1:
            cwd = os.path.join(cwd, os.path.expanduser(words[1]))
            continue
        for i, word in enumerate(words):
            name = os.path.basename(word)
            if name in ("bash", "sh", "zsh") and "-c" in words[i + 1:-1]:
                yield from find_pushes(words[words.index("-c", i) + 1], cwd)
                break
            if name == "git":
                repo, rest = cwd, words[i + 1:]
                while rest and rest[0].startswith("-"):
                    if rest[0] == "-C" and len(rest) > 1:
                        repo = os.path.join(repo, os.path.expandvars(os.path.expanduser(rest[1])))
                    rest = rest[2 if rest[0] in GIT_OPTIONS_WITH_VALUE else 1:]
                if rest[:1] == ["push"]:
                    yield repo, rest[1:]
                break
            if "=" not in word and name not in ("sudo", "env", "command", "exec", "time", "timeout", "nohup") \
                    and not re.fullmatch(r"-.*|\d+[smh]?", word):
                break


def git(repo, *args):
    done = subprocess.run(["git", "-C", repo, *args], capture_output=True, text=True)
    return done.stdout.strip()


def remote_url(repo, args):
    positional, skip = [], False
    for arg in args:
        if skip:
            skip = False
        elif arg in PUSH_OPTIONS_WITH_VALUE:
            skip = True
        elif not arg.startswith("-"):
            positional.append(arg)
    branch = git(repo, "branch", "--show-current")
    remote = positional[0] if positional else (
        git(repo, "config", f"branch.{branch}.pushRemote")
        or git(repo, "config", "remote.pushDefault")
        or git(repo, "config", f"branch.{branch}.remote")
        or "origin")
    return git(repo, "remote", "get-url", "--push", remote) or remote


def is_allowed(url):
    try:
        with open(ALLOWLIST) as f:
            allowed = {line.split("#")[0].strip().lower() for line in f} - {""}
    except FileNotFoundError:
        return False
    github = re.fullmatch(r"(?:git@github\.com:|(?:https|ssh)://(?:[^@/]+@)?github\.com/)(.+?)(?:\.git)?/?", url)
    return url.lower() in allowed or bool(github and github[1].lower() in allowed)


def copy(text):
    for tool in CLIPBOARDS:
        try:
            subprocess.run(tool, input=text, text=True, check=True, timeout=5,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            return True
        except (OSError, subprocess.SubprocessError):
            pass
    return False


payload = json.load(sys.stdin)
pushes = find_pushes(payload["tool_input"]["command"], payload.get("cwd") or os.getcwd())
blocked = [(repo, args) for repo, args in pushes if not is_allowed(remote_url(repo, args))]
if blocked:
    command = " && ".join(
        shlex.join(["git", "-C", git(repo, "rev-parse", "--show-toplevel") or os.path.normpath(repo), "push", *args])
        for repo, args in blocked)
    copied = "It is on the user's clipboard" if copy(command) else "The clipboard isn't available"
    sys.exit(print(f"Blocked: the user pushes this repo. Don't try another way. {copied}; "
                   f"finish the other steps, then show the user this command:\n{command}", file=sys.stderr) or 2)
PY

printf '%s' "$payload" | python3 -I -c "$code"
case $? in
  0) exit 0 ;;
  2) exit 2 ;;
  *) echo "Blocked: push-guard.sh could not check this command, which mentions a push." >&2; exit 2 ;;
esac
