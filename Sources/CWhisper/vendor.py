#!/usr/bin/env python3
"""Re-vendor whisper.cpp + ggml into this directory (Sources/CWhisper).

    python3 Sources/CWhisper/vendor.py [path/to/whisper.cpp checkout]

Without a path it clones the pinned tag into .build/whisper.cpp-<tag> (git-ignored).
Copies only what a macOS arm64 build with the CPU, Metal and BLAS (Accelerate) backends needs, then
generates two files CMake would normally generate:

  ggml/src/ggml-version.h              version strings
  ggml/src/ggml-metal/ggml-metal-embed.s  the Metal kernel sources, flattened exactly like
                                       ggml-metal/CMakeLists.txt does for GGML_METAL_EMBED_LIBRARY,
                                       as assembler data. ggml compiles them with the Metal framework
                                       at runtime, so the build needs no `metal` tool and no Xcode.
"""
import os, re, shutil, subprocess, sys

TAG = "v1.9.6"
COMMIT = "96ec4d9823e9d0211944172da35f9f29134af990"
REPO = "https://github.com/ggml-org/whisper.cpp"

HERE = os.path.dirname(os.path.abspath(__file__))

PUBLIC_HEADERS = ["ggml.h", "ggml-alloc.h", "ggml-backend.h", "ggml-cpu.h", "ggml-cpp.h", "ggml-opt.h", "gguf.h",
                  "ggml-metal.h", "ggml-blas.h"]
GGML_BASE = ["ggml.c", "ggml.cpp", "ggml-alloc.c", "ggml-backend.cpp", "ggml-backend-meta.cpp", "ggml-opt.cpp",
             "ggml-threading.cpp", "ggml-quants.c", "gguf.cpp", "ggml-backend-dl.cpp", "ggml-backend-reg.cpp"]
CPU_DIRS = ["", "amx", "tiled", "llamafile"]
CPU_ARM = ["arch/arm/quants.c", "arch/arm/repack.cpp"]
WHISPER = ["whisper.cpp", "whisper-arch.h", "whisper-logging.h", "aneforge/whisper-aneforge.h",
           "aneforge/whisper-aneforge.cpp"]
SRC_EXT = (".c", ".cpp", ".h", ".m")


def sh(*cmd, cwd=None):
    return subprocess.run(cmd, cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


def copy(src, dst):
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    shutil.copy2(src, dst)


def copy_dir_sources(src_dir, dst_dir):
    for name in sorted(os.listdir(src_dir)):
        if name.endswith(SRC_EXT) and os.path.isfile(os.path.join(src_dir, name)):
            copy(os.path.join(src_dir, name), os.path.join(dst_dir, name))


def metal_kinds(metal_dir):
    cm = open(os.path.join(metal_dir, "CMakeLists.txt")).read()
    block = cm.split("set(METALLIB_KERNEL_SOURCES", 1)[1].split(")", 1)[0]
    return re.findall(r"kernels/([\w-]+)\.metal", block)


def flatten(metal_dir, ggml_src, kind):
    """Mirror the five sed/cat steps in ggml-metal/CMakeLists.txt (GGML_METAL_EMBED_LIBRARY)."""
    kdir = os.path.join(metal_dir, "kernels")
    src = open(os.path.join(kdir, f"{kind}.metal")).read()
    parts = ["common.h"]
    for inc in ["dequantize.h", "quantize.h", "fa_common.metal", "fa_vec_common.metal"]:
        if re.search(r'^#include "' + re.escape(inc) + '"', src, re.M):
            parts.append(inc)
    text = "".join(open(os.path.join(kdir, p)).read() for p in parts) + src
    drop = re.compile(r'#include "(common\.h|dequantize\.h|quantize\.h|fa_common\.metal|fa_vec_common\.metal)"|#pragma once')
    common = open(os.path.join(ggml_src, "ggml-common.h")).read()
    impl = open(os.path.join(metal_dir, "ggml-metal-impl.h")).read()
    out = []
    for line in text.splitlines(keepends=True):
        if drop.search(line):
            continue
        if "__embed_ggml-common.h__" in line:
            out.append(common)
            continue
        if '#include "ggml-metal-impl.h"' in line:
            out.append(impl)
            continue
        out.append(line)
    return "".join(out)


def asm_ascii(data: bytes):
    lines, cur = [], []
    for b in data:
        c = chr(b)
        if c == "\\":
            cur.append("\\\\")
        elif c == '"':
            cur.append('\\"')
        elif c == "\n":
            cur.append("\\n")
            lines.append('    .ascii "' + "".join(cur) + '"')
            cur = []
        elif 0x20 <= b < 0x7f:
            cur.append(c)
        else:
            cur.append("\\%03o" % b)
    if cur:
        lines.append('    .ascii "' + "".join(cur) + '"')
    return "\n".join(lines)


def main():
    up = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else os.path.join(HERE, "..", "..", ".build", f"whisper.cpp-{TAG}")
    if not os.path.isdir(up):
        sh("git", "clone", "--quiet", "--depth", "1", "--branch", TAG, REPO, up)
    head = sh("git", "rev-parse", "HEAD", cwd=up)
    if head != COMMIT:
        sys.exit(f"{up} is at {head}, expected {COMMIT} ({TAG})")

    for d in ["include", "whisper", "ggml"]:
        shutil.rmtree(os.path.join(HERE, d), ignore_errors=True)
    copy(os.path.join(up, "LICENSE"), os.path.join(HERE, "LICENSE"))

    copy(os.path.join(up, "include", "whisper.h"), os.path.join(HERE, "include", "whisper.h"))
    for h in PUBLIC_HEADERS:
        copy(os.path.join(up, "ggml", "include", h), os.path.join(HERE, "include", h))
    with open(os.path.join(HERE, "include", "module.modulemap"), "w") as f:
        f.write('module CWhisper {\n    header "whisper.h"\n    link "c++"\n    export *\n}\n')

    for name in WHISPER:
        copy(os.path.join(up, "src", name), os.path.join(HERE, "whisper", name))

    gsrc, gdst = os.path.join(up, "ggml", "src"), os.path.join(HERE, "ggml", "src")
    for name in GGML_BASE:
        copy(os.path.join(gsrc, name), os.path.join(gdst, name))
    for name in sorted(os.listdir(gsrc)):
        if name.endswith(".h"):
            copy(os.path.join(gsrc, name), os.path.join(gdst, name))
    for sub in CPU_DIRS:
        copy_dir_sources(os.path.join(gsrc, "ggml-cpu", sub), os.path.join(gdst, "ggml-cpu", sub))
    for name in CPU_ARM:
        copy(os.path.join(gsrc, "ggml-cpu", name), os.path.join(gdst, "ggml-cpu", name))
    copy_dir_sources(os.path.join(gsrc, "ggml-metal"), os.path.join(gdst, "ggml-metal"))
    copy(os.path.join(gsrc, "ggml-blas", "ggml-blas.cpp"), os.path.join(gdst, "ggml-blas", "ggml-blas.cpp"))

    cm = open(os.path.join(up, "ggml", "CMakeLists.txt")).read()
    ver = ".".join(re.search(rf"set\(GGML_VERSION_{p} (\d+)\)", cm).group(1) for p in ["MAJOR", "MINOR", "PATCH"])
    with open(os.path.join(gdst, "ggml-version.h"), "w") as f:
        f.write(f'#pragma once\n\n#define GGML_VERSION "{ver}"\n#define GGML_COMMIT  "{COMMIT[:8]}"\n')

    metal = os.path.join(gsrc, "ggml-metal")
    out = [f"// Generated by Sources/CWhisper/vendor.py from whisper.cpp {TAG} ({COMMIT[:8]}). Do not edit.",
           "// Flattened Metal kernel sources, one start/end symbol pair per library (see ggml-metal-device.m).",
           ".section __DATA,__ggml_metallib"]
    for kind in metal_kinds(metal):
        sym = kind.replace("-", "_")
        out += [f".globl _ggml_metallib_{sym}_start", f"_ggml_metallib_{sym}_start:",
                asm_ascii(flatten(metal, gsrc, kind).encode()),
                f".globl _ggml_metallib_{sym}_end", f"_ggml_metallib_{sym}_end:"]
    with open(os.path.join(gdst, "ggml-metal", "ggml-metal-embed.s"), "w") as f:
        f.write("\n".join(out) + "\n")
    print(f"vendored whisper.cpp {TAG} ({head[:8]}), ggml {ver} into {HERE}")


if __name__ == "__main__":
    main()
