"""Windows-MSVC code generation with Swift.org swiftc, LLVM clang and lld-link."""

from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import shlex
import subprocess

from sources import CRYPTO_REV, REPO, SWIFT, dependencies, digest

NATIVE_TARGETS = ("CCryptoBoringSSL", "CCryptoBoringSSLShims", "CXKCP", "CXKCPShims")
SWIFT_TARGETS = ("CryptoBoringWrapper", "Crypto")


class Toolchain:
    def __init__(self, work, jobs, verbose):
        self.work, self.jobs, self.verbose = work, jobs, verbose
        llvm, self.clang64 = dependencies(work)
        self.bin = llvm / "bin"
        self.sdk = work / "Windows.sdk/usr"
        self.swift = work / f"swift-{SWIFT}.xctoolchain/usr/bin/swiftc"
        self.crypto = work / "packages/swift-crypto/Sources"
        self.objects = work / "objects"
        self.modules = self.objects / "crypto"
        self.headers = [self.crypto / target / "include" for target in NATIVE_TARGETS]
        windows = work / "xwin"
        self.include = [windows / p for p in (
            "crt/include", "sdk/include/ucrt", "sdk/include/shared", "sdk/include/um", "sdk/include/winrt",
        )]
        self.libraries = [windows / p for p in (
            "crt/lib/x86_64", "sdk/lib/ucrt/x86_64", "sdk/lib/um/x86_64",
        )]
        self.runtime = self.sdk / "lib/swift/windows/x86_64"
        for path in (self.swift, self.bin / "lld-link", self.runtime / "swiftrt.obj",
                     self.clang64 / "lib/libz.dll.a", self.crypto / "Crypto", *self.include):
            if not path.exists():
                raise SystemExit(f"Missing {path}. See windows/tools/swift/README.md.")
        self.builtins, = (llvm / "lib/clang").glob("*/lib/windows/libclang_rt.builtins-x86_64.a")
        self.cache = work / "cache/modules"
        tmp = work / "cache/tmp"
        for folder in (self.modules, self.cache, tmp):
            folder.mkdir(exist_ok=True, parents=True)
        self.env = dict(os.environ, TMPDIR=str(tmp), CLANG_MODULE_CACHE_PATH=str(self.cache))

    def run(self, *args):
        if self.verbose:
            print(shlex.join(map(str, args)), flush=True)
        subprocess.run(args, check=True, env=self.env)

    def native(self, source, obj, flags):
        # Use the MSVC ABI and its DLL runtime even though clang came with LLVM-MinGW.
        # Clang's own intrinsic headers must precede the Microsoft headers for C++.
        cpp = source.suffix in (".cc", ".cpp")
        self.run(
            self.bin / ("clang++" if cpp else "clang"), "--no-default-config",
            "-target", "x86_64-pc-windows-msvc", "-fms-compatibility-version=19.44",
            "-fms-runtime-lib=dll", "-D_WIN32_WINNT=0x0A00", "-Wno-ignored-attributes",
            "-Wno-nonportable-include-path", "-O2", "-DNDEBUG",
            f"-ffile-prefix-map={Path.home()}=/builder",
            f"-ffile-prefix-map={REPO}=coset", f"-ffile-prefix-map={self.work}=toolchain",
            *(arg for d in self.include for arg in ("-idirafter", d)),
            *flags, "-c", source, "-o", obj,
        )

    def compile(self, name, files, output, *, flags=(), static=False, check=False, qa=False, swift="5"):
        """Compile a whole module. Static Swift dependencies need a matching .swiftmodule."""
        print("Checking" if check else "Compiling", name, f"({len(files)} Swift sources)", flush=True)
        obj = output / f"{name}.obj"
        args = [
            "-target", "x86_64-unknown-windows-msvc", "-sdk", self.sdk.parent,
            "-module-name", name, "-swift-version", swift, "-parse-as-library",
            "-module-cache-path", self.cache, "-whole-module-optimization",
            "-Xfrontend", "-disable-all-autolinking",
            "-file-prefix-map", f"{Path.home()}=/builder", "-debug-prefix-map", f"{Path.home()}=/builder",
        ]
        for folder in (self.modules, self.sdk / "include", *self.headers):
            args.extend(["-I", folder])
        # Swift's Clang importer needs the SDK module maps before the built-in float.h.
        cc = ["-fms-compatibility-version=19.44", "-Wno-ignored-attributes",
              "-Wno-nonportable-include-path", "-Wno-pragma-pack"]
        for folder in self.include:
            cc.extend(["-isystem", folder])
        for arg in cc:
            args.extend(["-Xcc", arg])
        if qa:
            args.append("-DCOSET_QA")
        if static:
            args.append("-static")
        if check:
            args.append("-typecheck")
        else:
            args.extend(["-Onone" if qa else "-O", "-emit-object", "-o", obj])
            if static:
                args.extend(["-emit-module", "-emit-module-path", output / f"{name}.swiftmodule"])
        self.run(self.swift, *args, *flags, *files)
        return obj

    def build_crypto(self):
        """Build the exact Windows targets from the pinned swift-crypto manifest."""
        pins = json.loads((REPO / "Package.resolved").read_text())["pins"]
        revision = next(pin["state"]["revision"] for pin in pins if pin["identity"] == "swift-crypto")
        if revision != CRYPTO_REV:
            raise ValueError("Update Swift Crypto inputs and target flags to match Package.resolved")
        archive = self.modules / "swift-crypto-native.a"
        objects = [self.modules / f"{name}.obj" for name in SWIFT_TARGETS]
        outputs = [archive, *objects, *(obj.with_suffix(".swiftmodule") for obj in objects)]
        marker = self.modules / "inputs.sha256"
        signature = hashlib.sha256()
        signature.update(Path(__file__).read_bytes())
        signature.update(str(self.work).encode())
        for file in sorted(self.crypto.rglob("*")):
            if file.is_file():
                signature.update(str(file.relative_to(self.crypto)).encode())
                signature.update(file.read_bytes())
        for file in (self.include[1] / "corecrt.h", self.bin / "clang", self.swift):
            signature.update(digest(file).encode())
        if (all(p.is_file() for p in outputs) and marker.is_file()
                and marker.read_text() == signature.hexdigest()):
            return [*objects, archive]

        exclude = {"crypto/bio/connect.cc", "crypto/bio/socket_helper.cc", "crypto/bio/socket.cc"}
        files = sorted(
            file for name in NATIVE_TARGETS
            for file in (self.crypto / name).rglob("*")
            if file.suffix in (".cc", ".c") and file.relative_to(self.crypto / name).as_posix() not in exclude
        )

        def compile_file(pair):
            index, file = pair
            obj = self.modules / f"native-{index}.obj"
            lang = ["-std=c++17", "-fno-exceptions", "-fno-rtti"] if file.suffix == ".cc" else ["-std=c11"]
            self.native(file, obj, [
                *lang, "-D_HAS_EXCEPTIONS=0", "-DWIN32_LEAN_AND_MEAN", "-DNOMINMAX",
                "-D_CRT_SECURE_NO_WARNINGS", "-DXKCP_has_KeccakP1600",
                "-ffunction-sections", "-fdata-sections", *(f"-I{path}" for path in self.headers),
            ])
            return obj

        print(f"Compiling {len(files)} native Swift Crypto sources", flush=True)
        with ThreadPoolExecutor(self.jobs) as pool:
            native = list(pool.map(compile_file, enumerate(files)))
        # Use a fresh archive so removed sources cannot persist across upgrades.
        fresh = archive.with_suffix(".new")
        fresh.unlink(missing_ok=True)
        self.run(self.bin / "llvm-ar", "rcs", fresh, *native)
        fresh.replace(archive)
        for name in SWIFT_TARGETS:
            flags = ["-package-name", "swift_crypto", "-enable-upcoming-feature", "MemberImportVisibility"]
            if name == "Crypto":
                flags.extend(["-DCRYPTO_IN_SWIFTPM", "-DCRYPTO_IN_SWIFTPM_FORCE_BUILD_API"])
            files = sorted((self.crypto / name).rglob("*.swift"))
            self.compile(name, files, self.modules, swift="6", static=True, flags=flags)
        marker.write_text(signature.hexdigest())
        return [*objects, archive]

    def link(self, name, output, objects, libraries=()):
        """Run lld-link directly to avoid selecting a Darwin linker or host SDK."""
        target = output / f"{name}.dll"
        system = [
            "msvcrt", "vcruntime", "ucrt", "oldnames", "msvcprt", "kernel32", "bcrypt",
            "advapi32", "user32", "crypt32", "ws2_32", "shell32", "ole32",
        ]
        self.run(
            self.bin / "lld-link", "/DLL", "/NOLOGO", "/MACHINE:X64", "/OPT:REF", "/OPT:ICF",
            "/Brepro", "/DYNAMICBASE", "/HIGHENTROPYVA", "/NXCOMPAT", f"/OUT:{target}",
            f"/IMPLIB:{output / name}.lib", *(f"/LIBPATH:{lib}" for lib in [*self.libraries, self.runtime]),
            self.runtime / "swiftrt.obj", *objects, *sorted(self.runtime.glob("*.lib")),
            *libraries, *(f"{lib}.lib" for lib in system), self.builtins,
        )
        return target
