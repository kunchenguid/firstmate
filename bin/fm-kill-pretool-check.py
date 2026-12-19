import os
import re
import shlex
import signal
import sys

SEPARATORS = set(";&|()<>")
SHELLS = {"sh", "bash", "zsh", "dash", "ksh"}
# Wrappers that run the next word as the command, with their value options.
PREFIXES = {
    "sudo": {"-u", "-g", "-U", "-C", "-h", "-p", "-r", "-t", "-D", "-R", "-T",
             "--user", "--group", "--other-user", "--close-from", "--host", "--prompt",
             "--role", "--type", "--chdir", "--chroot", "--command-timeout"},
    "doas": {"-u", "-C"},
    "env": {"-u", "-C", "-S", "-P", "--unset", "--chdir", "--split-string"},
    "xargs": {"-I", "-n", "-P", "-L", "-s", "-E", "-d", "-a", "-J", "-R",
              "--max-args", "--max-procs", "--max-lines", "--max-chars", "--eof",
              "--delimiter", "--arg-file", "--replace"},
    "timeout": {"-s", "-k", "--signal", "--kill-after"},
    "nice": {"-n", "--adjustment"},
    "exec": {"-a"},
    "command": set(), "nohup": set(), "builtin": set(), "time": set(),
}
# command -v and command -V only look a name up; they run nothing.
LOOKUP_ONLY = {"v", "V"}
# Short option letters that take a value; the rest of the word, or the next word, is that value.
VALUE_LETTERS = {"pkill": "FGgjMNPstUu", "killall": "ctu"}
VALUE_LONG = {"--signal", "--euid", "--uid", "--group", "--pgroup", "--parent", "--session",
              "--terminal", "--ns", "--nslist", "--pidfile", "--runstates", "--env", "--cgroup"}
SIGNALS = {s.name[3:] for s in signal.Signals}
FULL = "pkill -f matches every process whose full command line contains the pattern, including other lanes and captains"


def tokenize(text):
    text = text.replace("\n", ";").replace("`", ";")
    try:
        lexer = shlex.shlex(text, posix=True, punctuation_chars=";&|()<>")
        lexer.whitespace_split = True
        return list(lexer)
    except ValueError:
        return re.findall(r"[;&|()<>]+|[^\s;&|()<>]+", text)


def closing_paren(text, start):
    """Index of the ) that closes a $( ) whose body starts at start, skipping
    parentheses inside quotes; len(text) when it never closes."""
    depth, quote, j = 1, None, start
    while j < len(text):
        c = text[j]
        if quote == "'":
            if c == "'":
                quote = None
        elif c == "\\":
            j += 1
        elif c in "'\"" and quote is None:
            quote = c
        elif c == '"' and quote == '"':
            quote = None
        elif quote is None and c == "(":
            depth += 1
        elif quote is None and c == ")":
            depth -= 1
            if depth == 0:
                return j
        j += 1
    return len(text)


def substitutions(text):
    """The bodies of every $( ) and backtick the shell would run: those outside
    single quotes, bare or inside double quotes."""
    found, i, quote = [], 0, None
    while i < len(text):
        c = text[i]
        if quote == "'":
            if c == "'":
                quote = None
        elif c == "\\":
            i += 1
        elif c == "'" and quote is None:
            quote = "'"
        elif c == '"':
            quote = None if quote == '"' else '"'
        elif c == "`":
            end = text.find("`", i + 1)
            end = len(text) if end < 0 else end
            found.append(text[i + 1:end])
            i = end
        elif text.startswith("$(", i):
            end = closing_paren(text, i + 2)
            found.append(text[i + 2:end])
            i = end
        i += 1
    return found


def simple_commands(tokens):
    words = []
    for token in tokens:
        if token and set(token) <= SEPARATORS:
            if words:
                yield words
            words = []
        else:
            words.append(token)
    if words:
        yield words


def check_kill(name, args):
    pattern_seen = False
    skip = False
    for word in args:
        if skip:
            skip = False
            continue
        if not (word.startswith("-") and len(word) > 1):
            pattern_seen = True
            continue
        if pattern_seen:
            return f"{name} has the option {word} after its pattern, and BSD {name} reads it as another pattern"
        if word.startswith("--"):
            if name == "pkill" and word.split("=")[0] == "--full":
                return FULL
            skip = word in VALUE_LONG
            continue
        body = word[1:]
        if body.isdigit() or body.upper().removeprefix("SIG") in SIGNALS:
            continue
        for position, letter in enumerate(body):
            if name == "pkill" and letter == "f":
                return FULL
            if letter in VALUE_LETTERS[name]:
                skip = position == len(body) - 1
                break
    return None


def check(text, depth=0):
    if depth > 8:
        if "pkill" in text or "killall" in text:
            return "pkill or killall is nested too deeply to check"
        return None
    for body in substitutions(text):
        found = check(body, depth + 1)
        if found:
            return found
    for words in simple_commands(tokenize(text)):
        i = 0
        while i < len(words):
            name = os.path.basename(words[i])
            if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", words[i]):
                i += 1
            elif name in PREFIXES:
                options = []
                for word in words[i + 1:]:
                    if not word.startswith("-"):
                        break
                    options.append(word)
                if name == "command" and any(set(o[1:]) & LOOKUP_ONLY for o in options):
                    i = len(words)
                    break
                i += 1
                while i < len(words):
                    word = words[i]
                    if name == "env" and (word in ("-S", "--split-string") or word.startswith(("-S", "--split-string="))):
                        if word in ("-S", "--split-string"):
                            command, rest = (words[i + 1], words[i + 2:]) if i + 1 < len(words) else ("", [])
                        else:
                            command = word.split("=", 1)[1] if word.startswith("--") else word[2:]
                            rest = words[i + 1:]
                        # env splits the string into words and appends the remaining arguments.
                        found = check(" ".join([command] + [shlex.quote(r) for r in rest]), depth + 1)
                        if found:
                            return found
                        i = len(words)
                        break
                    if word.startswith("-"):
                        i += 2 if word in PREFIXES[name] else 1
                    elif (name == "env" and "=" in word) or (name == "timeout" and word[:1].isdigit()):
                        i += 1
                    else:
                        break
            else:
                break
        if i >= len(words):
            continue
        name, args = os.path.basename(words[i]), words[i + 1:]
        if name == "eval":
            found = check(" ".join(args), depth + 1)
        elif name in SHELLS:
            found = None
            for j, arg in enumerate(args):
                if arg == "-c" or (arg.startswith("-") and not arg.startswith("--") and "c" in arg[1:]):
                    if j + 1 < len(args):
                        found = check(args[j + 1], depth + 1)
                    break
        elif name in VALUE_LETTERS:
            found = check_kill(name, args)
        else:
            found = None
        if found:
            return found
    return None


try:
    reason = check(sys.argv[1])
except Exception:
    reason = None
if reason:
    print(reason)
