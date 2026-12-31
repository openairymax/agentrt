#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# AgentRT 死信号反查（0.1.21 §45.91 / Gate 53）
#
# 判据：**设计中有、运行中为空**的两类信号必须被点名，而不是等到发行自查
#   靠人肉读代码才发现：
#   W 统计字段只读不写——结构体里对外承诺的计数/时延字段，全仓只有读点，
#     没有任何赋值、自增或取地址传入的写点，读到的值恒为初值（典型：
#     A2A 的三个 task 计数与两段累计时延，曾长期恒 0 而被当作已实现）。
#   C 导出原型零调用——头文件里声明的函数在全部 .c 中没有任何词引用，
#     实现再完整也不会被执行（典型：cupolas 守卫聚合层初始化函数零调用，
#     拦截点因 is_enabled() 恒 0 而 fail-open 空转）。
#
# 为何不看测试树：测试里给字段赋值、调用函数只能证明「测过」，不能证明
#   「运行时接上了」；把测试算进写点/调用点，本判据的两类缺陷都会被用例掩盖。
#
# 为何以词引用而非调用点判 C：函数经 `&fn` 注册进分发表、经 `p = fn` 指派
#   都算接上线；只认 `fn(` 会把它们误判成死码。取地址写入同理：`&s->f` 传入
#   pthread_mutex_init/memcpy 的字段是「被填充」，不是「只读」。
#
# 口径边界（诚实声明）：不做数据流分析。经 `*p = *q` 整结构体拷贝、经联合体
#   别名写入的字段可能仍被判为只读；此类条目进基线冻结，新增闸门只拦「新
#   增的死信号」，不追溯既有债务。
#
# 用法:
#   dead_signal.py --root <agent-workload>                 报告
#   dead_signal.py --root <根> --baseline <文件> --check    基线外新增即非零退出
#   dead_signal.py --root <根> --baseline <文件> --update-baseline  重生成基线
#   dead_signal.py --selftest
# 退出码: 0 = 通过/仅报告；1 = 基线外新增死信号；2 = 环境错误
import argparse
import contextlib
import os
import re
import sys
import tempfile

SKIP_DIRS = {".git", "build", "third_party", "cmake", "packaging", "latest",
             "node_modules", "__pycache__", "tests"}
SUFFIX = ("_stats_t", "_metrics_t", "_counters_t", "_state_t")
EXTS = (".c", ".h")
# 字符常量必须排在字符串之前：`'"'` 是「双引号这个字符」，不是一个字符串的
# 开头。只认字符串的剥离会把 `if (*p == '"')` 之后直到下一个真正的 `"` 之间
# 整段代码当作字符串正文吃掉——早先 async_storage_utils.c 与 stream_critic_
# correct.c 因此被判「零引用」，实际是定义被吞掉了，是闸门自己在说谎。
STRIP = re.compile(r"/\*.*?\*/|//[^\n]*|'(?:\\.|[^'\\])*'|\"(?:\\.|[^\"\\])*\"", re.S)
WORD = re.compile(r"[A-Za-z_]\w*")
TYPEDEF = re.compile(r"typedef\s+struct\s*\{")
PROTO = re.compile(r"^\s*(?:extern\s+)?([A-Za-z_][\w\s\*]*?[\s\*])([A-Za-z_]\w+)\s*\(", re.M)
# `return Foo(...)`、`if (Foo(...))` 与 `static int Foo(...)` 在语法上是同一形状，
# 头文件里出现语句级调用会把被调函数当成「本仓声明的原型」。基线里
# InterlockedExchangePointer（winnt.h 的系统 API）就是这样被误判的。
STATEMENTS = {"return", "if", "else", "while", "for", "switch", "case", "do",
              "goto", "break", "continue", "sizeof", "defined", "assert"}
ACCESS = re.compile(r"(?:\.|->)\s*([a-z_]\w*)")
# 取地址即「被填充」：`&s->f` 传给 pthread_mutex_init / memcpy 时字段会变。
# 只看紧邻的前缀（`&s` / `&(s`），且 `&&` 不算取地址。
ADDR = re.compile(r"(?<!&)&\s*\(?\s*[\w\[\]\.>-]*$")
# 首参即目的地的写入族：字符数组/缓冲区字段的写点不在 `=` 上，而在这类调用里。
# 少了这一族，`safe_strcpy(mod->module_name, …)` 会被判成「只读」。
WRITERS = {"memset", "memcpy", "memmove", "strcpy", "strncpy", "strcat", "strncat",
           "sprintf", "snprintf", "vsnprintf", "sscanf", "safe_strcpy", "safe_strncpy",
           "strlcpy", "strlcat", "bzero", "explicit_bzero", "secure_zero"}
# 工程里的写入族一律经大写宏收口（AIRY_MEMCPY/AIRY_MEMSET/…）。只认小写标识符
# 会把 `AIRY_MEMCPY(s->h, …)` 判成只读——基线最初就把运行时完整性双哈希误
# 判成死字段，正是这条缺口；宏按 `_MEMCPY` 这类后缀认，避免把任意大写调用
# 当成写点而掩盖真缺陷。
WRITE_SUFFIX = tuple("_" + name.upper() for name in WRITERS)
UPPER_WRITERS = {name.upper() for name in WRITERS}
# 首个实参：最后一个 `(` 之后到字段前缀之间只有一条成员链（无逗号），说明字段
# 就是首参（目的地）；`memcpy(base, s->f, n)` 里字段是源，不算写。
ARG0 = re.compile(r"([A-Za-z_]\w*)\s*\(\s*([\w.>\-\[\]]*)$")
# 赋值点：允许下标（`->arr[i] = v` 与 `->arr[i]++` 都是写，数组字段的常态写点）。
ASSIGN = re.compile(r"^(?:\s*\[[^\]\n]*\])*\s*(?:[-+*/%&|^]?=|\+\+|--)")
FIELD = re.compile(r"^\s*(?:const\s+)?[A-Za-z_][\w\s\*]*?\b([a-z_]\w*)\s*(?:\[[^\]]*\])?\s*;", re.M)
NOT_A_FIELD = {"struct", "union", "enum", "return"}
KEYWORDS = {"if", "for", "while", "switch", "return", "sizeof", "typedef", "defined"}


def strip_comments(text):
    return STRIP.sub(" ", text)


def strip_directives(text):
    """把预处理指令（含反斜杠续行）整段置换为空白，保留行数与偏移。

    宏体里出现的 `atomic_load_n(p)` 形态与函数原型无法从语法上区分，
    续行的宏更是从行首看起来就像声明——不先剔除就会把宏名当成死函数。
    """
    out = []
    in_macro = False
    for line in text.splitlines(True):
        if in_macro or line.lstrip().startswith("#"):
            in_macro = line.rstrip("\n").endswith("\\")
            out.append("\n" if line.endswith("\n") else "")
            continue
        out.append(line)
    return "".join(out)


def sources(root):
    """产出 (相对路径, 去注释去字符串正文)；只走生产码，不进 tests 与三方件。"""
    for base, dirs, names in os.walk(root):
        dirs[:] = sorted(d for d in dirs if d not in SKIP_DIRS)
        for name in sorted(names):
            if not name.endswith(EXTS):
                continue
            path = os.path.join(base, name)
            try:
                with open(path, encoding="utf-8", errors="replace") as handle:
                    body = handle.read()
            except OSError:
                continue
            yield os.path.relpath(path, root), strip_directives(strip_comments(body))


def struct_body(text, start):
    """从 `typedef struct {` 的 `{` 之后扫到配对的 `}`，返回体文本与结束下标。"""
    depth = 1
    i = start
    while i < len(text) and depth:
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
        i += 1
    return text[start:i - 1], i


def stats_fields(files):
    """{字段名: 结构体名}；只认统计/状态类 typedef 结构体。"""
    found = {}
    for _, text in files:
        for match in TYPEDEF.finditer(text):
            body, end = struct_body(text, match.end())
            tail = re.match(r"\s*([A-Za-z_]\w*)\s*;", text[end:])
            if not tail or not tail.group(1).endswith(SUFFIX):
                continue
            for name in FIELD.findall(body):
                if name not in NOT_A_FIELD:
                    found.setdefault(name, tail.group(1))
    return found


def is_writer(name):
    """小写写入族或其大写宏形态（`AIRY_MEMCPY` 之类）都算写点。"""
    upper = name.upper()
    return name in WRITERS or upper in UPPER_WRITERS or upper.endswith(WRITE_SUFFIX)


def access_tally(files):
    """一次遍历得到 {字段: [读点, 写点]}；写点含赋值/自增/取地址（经指针填充）。

    逐字段再扫全树是 O(字段数 × 文件数)，实测 10s 量级；按 `.(字段)`/`->(字段)`
    统一取名只扫一遍，把门禁耗时压到秒级——门禁慢到影响流水线就会被跳过。
    """
    tally = {}
    for _, text in files:
        for match in ACCESS.finditer(text):
            slot = tally.setdefault(match.group(1), [0, 0])
            if ASSIGN.match(text[match.end():match.end() + 48]):
                slot[1] += 1
                continue
            head = text[:match.start()].rstrip()
            dest = ARG0.search(head[-80:])
            if ADDR.search(head) or (dest and is_writer(dest.group(1))):
                slot[1] += 1
            else:
                slot[0] += 1
    return tally


def proto_syms(files):
    """{符号: 声明头文件}；跳过 static（私有件）与函数指针成员。"""
    found = {}
    for rel, text in files:
        if not rel.endswith(".h"):
            continue
        for match in PROTO.finditer(text):
            prefix, sym = match.group(1), match.group(2)
            if sym in KEYWORDS or "static" in prefix:
                continue
            if prefix.split():
                if prefix.split()[0] in STATEMENTS:
                    continue
            found.setdefault(sym, rel)
    return found


def word_counts(files):
    """(.h 词频, .c 词频)；头文件看宏体引用，C 文件看调用/取地址。"""
    heads, bodies = {}, {}
    for rel, text in files:
        bucket = heads if rel.endswith(".h") else bodies
        for word in WORD.findall(text):
            bucket[word] = bucket.get(word, 0) + 1
    return heads, bodies


def collect(root):
    """返回排序后的键列表 `W 结构体.字段` / `C 符号`。"""
    files = list(sources(root))
    if not files:
        return None
    keys = []
    tally = access_tally(files)
    for name, owner in stats_fields(files).items():
        reads, writes = tally.get(name, (0, 0))
        if reads and not writes:
            keys.append(f"W {owner}.{name}")
    heads, bodies = word_counts(files)
    for sym, rel in proto_syms(files).items():
        if not bodies.get(sym) and heads.get(sym, 0) <= 1:
            keys.append(f"C {sym} ({rel})")
    return sorted(keys)


def load_baseline(path):
    keys = set()
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            text = line.split("#", 1)[0].strip()
            if text:
                keys.add(text)
    return keys


def save_baseline(path, keys):
    with open(path, "w", encoding="utf-8") as handle:
        handle.write("# Gate 53 死信号基线（0.1.21 §45.91）：只许减不许增\n")
        handle.write("# 键：W <结构体>.<字段>（只读不写）/ C <符号> (<声明头>)\n")
        handle.write("# 收敛后以 --update-baseline 重生成；新增条目须在提交信息里\n")
        handle.write("# 给出 RATCHET-JUSTIFY 并说明为何不能在本轮修掉。\n")
        for key in sorted(keys):
            handle.write(key + "\n")


def selftest():
    """七向自证：只读不写判红、被写放行、零调用原型判红、有引用放行、基线内放行、
    两侧漂移判红、字符常量后的引用不被字符串剥离吞掉。"""
    def fail(msg):
        print(f"dead-signal 自检 FAIL：{msg}", file=sys.stderr)
        return 1

    with tempfile.TemporaryDirectory(prefix="dead-signal-") as tmp:
        os.makedirs(os.path.join(tmp, "mod", "tests"))
        head = (
            "typedef struct {\n    unsigned long live_hits;\n    unsigned long dead_hits;\n"
            "    unsigned long macro_hits;\n} demo_stats_t;\n\n"
            "int demo_used(int a);\nint demo_unused(int a);\nint demo_quoted(int a);\n"
            "static inline int demo_probe(int a)\n{\n    if (demo_sys_a(a))\n"
            "        return demo_sys_b(a);\n    return 0;\n}\n"
        )
        body = (
            "unsigned long x;\nvoid f(demo_stats_t *s) {\n    s->live_hits += 1;\n"
            "    AIRY_MEMCPY(s->macro_hits, &x, 8);\n"
            "    x = s->dead_hits;\n    x = demo_used(1);\n}\n"
            "void g(const char *p) {\n    if (*p == '\"' || *p == '\\'')\n"
            "        x = demo_quoted(2);\n}\n"
        )
        test = "void t(demo_stats_t *s) { s->dead_hits = 1; }\n"
        open(os.path.join(tmp, "mod", "demo.h"), "w", encoding="utf-8").write(head)
        open(os.path.join(tmp, "mod", "demo.c"), "w", encoding="utf-8").write(body)
        open(os.path.join(tmp, "mod", "tests", "demo_test.c"), "w", encoding="utf-8").write(test)
        keys = collect(tmp)
        expect = {"W demo_stats_t.dead_hits", "C demo_unused (mod/demo.h)"}
        if keys is None or set(keys) != expect:
            return fail(f"实际 {keys}")
        base = os.path.join(tmp, "base.txt")
        argv = ["--root", tmp, "--baseline", base, "--check"]
        with open(os.devnull, "w", encoding="utf-8") as sink:
            cases = (
                ("基线覆盖全量应放行", set(keys), 0),
                ("基线外新增应判红", {"W demo_stats_t.dead_hits"}, 1),
                ("已消项留在基线应判红", set(keys) | {"C demo_orphan (mod/demo.h)"}, 1),
            )
            for label, frozen, want in cases:
                save_baseline(base, frozen)
                with contextlib.redirect_stdout(sink), contextlib.redirect_stderr(sink):
                    got = main(argv)
                if got != want:
                    return fail(f"{label}：期望 {want} 实际 {got}")
    print("dead-signal 自检：PASS（只读不写判红 / 被写放行 / 零调用判红 / "
          "有引用放行 / 基线内放行 / 两侧漂移判红 / 字符常量后引用可见 / "
          "语句级调用不算原型）")
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--root")
    ap.add_argument("--baseline")
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--update-baseline", action="store_true")
    ap.add_argument("--limit", type=int, default=80)
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args(argv)
    if args.selftest:
        return selftest()
    if not args.root or not os.path.isdir(args.root):
        print(f"dead-signal: 根目录无效：{args.root}", file=sys.stderr)
        return 2
    keys = collect(args.root)
    if keys is None:
        print(f"dead-signal: {args.root} 下没有任何 .c/.h（检查根）", file=sys.stderr)
        return 2
    print(f"root={args.root}")
    print(f"dead-signal={len(keys)}")
    if not args.check:
        for key in keys[:args.limit]:
            print(f"dead {key}")
    if args.update_baseline:
        if not args.baseline:
            print("dead-signal: --update-baseline 需要 --baseline", file=sys.stderr)
            return 2
        save_baseline(args.baseline, set(keys))
        print(f"baseline-updated={args.baseline}")
        return 0
    if not (args.check and args.baseline):
        return 0
    if not os.path.isfile(args.baseline):
        print(f"dead-signal: 基线缺失：{args.baseline}", file=sys.stderr)
        return 2
    base = load_baseline(args.baseline)
    new = sorted(set(keys) - base)
    gone = sorted(base - set(keys))
    for key in new:
        print(f"new-dead {key}")
    for key in gone:
        print(f"resolved {key}")
    print(f"baseline={len(base)} new={len(new)} resolved={len(gone)}")
    # 两侧都必须判红：新增是回归；已消项也判红，因为留在基线里的键会把同一
    # 缺陷的**再次出现**当成「既有债务」放行——基线只许减，减必须在本次提交
    # 里落账（--update-baseline），否则棘轮失效。
    if new or gone:
        if new:
            print(f"dead-signal: {len(new)} 个基线外死信号（Gate 53）", file=sys.stderr)
        if gone:
            print(f"dead-signal: {len(gone)} 个已消项仍在基线，请 --update-baseline", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
