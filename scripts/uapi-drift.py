#!/usr/bin/env python3
"""Lists what the kernel's io_uring uapi (and liburing's helpers) define and during doesn't.

    scripts/uapi-drift.py                     # latest released kernel and liburing vs the work tree
    scripts/uapi-drift.py --kernel v7.3       # a given kernel ref (tag, branch, commit)
    scripts/uapi-drift.py --rev origin/master # during's sources from a git revision
    scripts/uapi-drift.py --kernel-dir DIR    # headers from a local include/uapi/linux
    scripts/uapi-drift.py --no-helpers        # skip the liburing helper comparison

One line per difference, nothing when there is none (exit 0 either way, 2 on an error):

    const  NAME            a #define or enum member with no counterpart
    value  NAME: C=1 D=2   same name, different value (needs gcc, skipped without it)
    struct NAME            a struct that isn't mirrored
    field  STRUCT: a b     struct members that aren't mirrored
    helper NAME            a liburing io_uring_prep_*/io_uring_[un]register_* without counterpart
    header NAME            a header under linux/io_uring/ this script doesn't know

How C names map to D ones, and what is ignored on purpose, is in uapi-map.json.
The ref during was last synced with is the "Last changes from:" line of
source/during/io_uring.d; update it with every sync.
"""
import argparse, json, os, re, shutil, subprocess, sys, tempfile, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
KERNEL_GIT = "https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git"
KERNEL_RAW = [KERNEL_GIT + "/plain/include/uapi/linux/{path}?h={ref}",
              "https://raw.githubusercontent.com/torvalds/linux/{ref}/include/uapi/linux/{path}"]
KERNEL_LIST = "https://api.github.com/repos/torvalds/linux/contents/include/uapi/linux/io_uring?ref={ref}"
LIBURING_GIT = "https://github.com/axboe/liburing.git"
LIBURING_RAW = ["https://raw.githubusercontent.com/axboe/liburing/{ref}/src/include/liburing.h"]
D_SOURCES = ["source/during/io_uring.d", "source/during/package.d", "source/during/openat2.d"]


def die(msg):
    print("uapi-drift: " + msg, file=sys.stderr)
    sys.exit(2)


def fetch(urls, **kw):
    err = None
    for u in urls:
        try:
            with urllib.request.urlopen(u.format(**kw), timeout=30) as r:
                return r.read().decode()
        except Exception as e:  # try the next mirror
            err = e
    die("can't fetch %s: %s" % (urls[0].format(**kw), err))


def latest_tag(repo, pattern):
    out = subprocess.run(["git", "ls-remote", "--tags", "--refs", repo, pattern],
                         capture_output=True, text=True)
    if out.returncode:
        die("git ls-remote %s failed: %s" % (repo, out.stderr.strip()))
    tags = [l.split("refs/tags/")[1] for l in out.stdout.splitlines()]
    tags = [t for t in tags if re.search(r"\d$", t) and "rc" not in t]
    if not tags:
        die("no release tag in " + repo)
    return max(tags, key=lambda t: [int(n) for n in re.findall(r"\d+", t)])


def strip_comments(s):
    return re.sub(r"//[^\n]*", "", re.sub(r"/\*.*?\*/", "", s, flags=re.S))


def blocks(src, kw):
    """(name, body) of every `kw name { ... }`, nested braces included."""
    for m in re.finditer(r"\b%s\s+(\w+)\s*(?::\s*\w+\s*)?\{" % kw, src):
        i, depth = m.end(), 1
        while depth and i < len(src):
            depth += {"{": 1, "}": -1}.get(src[i], 0)
            i += 1
        yield m.group(1), src[m.end():i - 1]


def enum_members(body):
    return re.findall(r"^\s*(\w+)\s*(?:=[^,\n]*)?,?\s*$", body, re.M)


def fields(body):
    body = re.sub(r"\b(static\s+)?(struct|union)\s*\w*\s*\{", "", body)
    out = []
    for stmt in body.split(";"):
        stmt = re.sub(r"\[[^\]]*\]", "", stmt).replace("}", " ").strip()
        m = re.search(r"\w[\w\s\*]*\s\**(\w+)$", stmt)
        if m:
            out.append(m.group(1))
    return [f for f in out if not re.match(r"^_*(resv|pad|rsvd|reserved|unused)\w*$", f)]


def d_enum_values(dsrc):
    """Values of D enum members and manifest constants, where they are plain expressions."""
    vals = {}

    def ev(expr, scope):
        expr = re.sub(r"\b(0[xX][0-9a-fA-F]+|\d+)[uUlL]+\b", r"\1", expr)
        expr = re.sub(r"\bcast\(\w+\)", "", expr)
        try:
            return int(eval(expr, {"__builtins__": {}}, scope))
        except Exception:
            return None

    for m in re.finditer(r"^enum\s+(?:\w+\s+)?(\w+)\s*=\s*([^;{]+);", dsrc, re.M):
        vals[m.group(1)] = ev(m.group(2), vals)
    for name, body in blocks(dsrc, "enum"):
        scope, last = dict(vals), -1
        for mm in re.finditer(r"^\s*(\w+)\s*(?:=\s*([^,\n]+))?,?\s*$", body, re.M):
            last = ev(mm.group(2), scope) if mm.group(2) else (None if last is None else last + 1)
            scope[mm.group(1)] = vals[name + "." + mm.group(1)] = last
    return vals


def c_values(names, headers):
    """Values of C constants, through gcc. {} when there is no compiler."""
    cc = shutil.which("gcc") or shutil.which("cc")
    if not cc or not names:
        return {}
    with tempfile.TemporaryDirectory() as tmp:
        for path, text in headers.items():
            dst = os.path.join(tmp, "linux", path)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            open(dst, "w").write(text)
        src = "#include <stdio.h>\n" + "".join("#include <linux/%s>\n" % p for p in headers)
        src += "int main(void){\n"
        src += "".join('printf("%s %%lld\\n",(long long)(%s));\n' % (n, n) for n in names)
        src += "return 0;}\n"
        open(os.path.join(tmp, "v.c"), "w").write(src)
        exe = os.path.join(tmp, "v")
        r = subprocess.run([cc, "-w", "-I", tmp, "-o", exe, os.path.join(tmp, "v.c")],
                           capture_output=True, text=True)
        if r.returncode:
            print("uapi-drift: values not compared, gcc failed: " + r.stderr.strip()[:300], file=sys.stderr)
            return {}
        out = subprocess.run([exe], capture_output=True, text=True).stdout
        return {l.split()[0]: int(l.split()[1]) for l in out.splitlines()}


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--kernel", help="kernel ref (default: the latest release tag)")
    ap.add_argument("--kernel-dir", help="local include/uapi/linux instead of fetching")
    ap.add_argument("--liburing", help="liburing ref (default: the latest release tag)")
    ap.add_argument("--liburing-header", help="local liburing.h instead of fetching")
    ap.add_argument("--no-helpers", action="store_true", help="skip the liburing helpers")
    ap.add_argument("--rev", help="read during's sources from this git revision")
    args = ap.parse_args()
    cfg = json.load(open(os.path.join(ROOT, "scripts", "uapi-map.json")))

    # during
    dsrc = ""
    for f in D_SOURCES:
        if args.rev:
            r = subprocess.run(["git", "-C", ROOT, "show", "%s:%s" % (args.rev, f)], capture_output=True, text=True)
            if r.returncode:
                die("git show %s:%s failed: %s" % (args.rev, f, r.stderr.strip()))
            dsrc += r.stdout
        else:
            dsrc += open(os.path.join(ROOT, f)).read()
    dsrc = strip_comments(dsrc)
    denums = {n: set(enum_members(b)) for n, b in blocks(dsrc, "enum")}
    dstructs = {}
    for n, b in blocks(dsrc, "struct"):
        dstructs.setdefault(n, set()).update(fields(b))
    dvals = d_enum_values(dsrc)
    dfuncs = {n.lower() for n in re.findall(r"\b(\w+)\s*\(", dsrc)}

    # kernel headers
    out = []
    if args.kernel_dir:
        headers = {p: open(os.path.join(args.kernel_dir, p)).read() for p in cfg["headers"]}
    else:
        ref = args.kernel or latest_tag(KERNEL_GIT, "v*")
        headers = {p: fetch(KERNEL_RAW, path=p, ref=ref) for p in cfg["headers"]}
        try:  # best effort: a new header under linux/io_uring/
            with urllib.request.urlopen(KERNEL_LIST.format(ref=ref), timeout=30) as r:
                known = set(cfg["headers"]) | set(cfg["headers_ignored"])
                out += ["header io_uring/" + e["name"] for e in json.load(r)
                        if "io_uring/" + e["name"] not in known]
        except Exception:
            pass
    csrc = strip_comments("\n".join(headers.values())).replace("\\\n", " ")

    def d_name(c):
        """The D name C constant `c` is mirrored as, or None."""
        alias = cfg["const_aliases"].get(c)
        if alias:
            enum, _, member = alias.rpartition(".")
            if (member in denums.get(enum, ())) if enum else re.search(r"\b%s\b" % alias, dsrc):
                return alias
        for prefix, enum, keep in cfg["enum_prefixes"]:
            if c.startswith(prefix) and keep + c[len(prefix):] in denums.get(enum, ()):
                return enum + "." + keep + c[len(prefix):]
        return c if re.search(r"\b%s\b" % c, dsrc) else None

    names = re.findall(r"^\s*#\s*define\s+(\w+)\s+\S", csrc, re.M)
    for _, body in blocks(csrc, "enum"):
        names += enum_members(body)
    for body in re.findall(r"\benum\s*\{(.*?)\}", csrc, re.S):
        names += enum_members(body)
    ignored = [re.compile(p) for p in cfg["const_ignored"]]
    names = [n for n in dict.fromkeys(names) if not any(p.search(n) for p in ignored)]
    mirrored = {}
    for n in names:
        d = d_name(n)
        if d is None:
            out.append("const  " + n)
        else:
            mirrored[n] = d
    cvals = c_values(list(mirrored), headers)
    for n, d in mirrored.items():
        dv = dvals.get(d)
        mask = 0xffffffff if n in cvals and 0 <= cvals[n] <= 0xffffffff else 0xffffffffffffffff
        if n in cvals and dv is not None and (cvals[n] & mask) != (dv & mask):
            out.append("value  %s: C=%d D=%d" % (n, cvals[n], dv))

    for n, body in blocks(csrc, "struct"):
        dn = cfg["struct_aliases"].get(n, n)
        if dn not in dstructs:
            out.append("struct " + n)
            continue
        missing = [f for f in dict.fromkeys(fields(body))
                   if cfg["field_aliases"].get(n + "." + f, f) not in dstructs[dn]]
        if missing:
            out.append("field  %s: %s" % (n, " ".join(missing)))

    # liburing helpers
    if not args.no_helpers:
        if args.liburing_header:
            lib = open(args.liburing_header).read()
        else:
            lib = fetch(LIBURING_RAW, ref=args.liburing or latest_tag(LIBURING_GIT, "liburing-*"))
        hignored = [re.compile(p) for p in cfg["helper_ignored"]]
        for h in sorted(set(re.findall(r"\b(io_uring_(?:prep|register|unregister)\w*)\s*\(", strip_comments(lib)))):
            if any(p.search(h) for p in hignored):
                continue
            want = cfg["helper_aliases"].get(h, h[len("io_uring_"):].replace("_", ""))
            if want.lower() not in dfuncs:
                out.append("helper " + h)

    if out:
        print("\n".join(out))


if __name__ == "__main__":
    main()
