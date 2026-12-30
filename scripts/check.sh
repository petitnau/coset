#!/bin/bash
# Real folder agents, isolated directory and disposable macOS test bundles.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 -B scripts/typeset.py
python3 -B tests/icons.py
export MACOSX_DEPLOYMENT_TARGET=14.0
export CFLAGS="${CFLAGS:--mmacosx-version-min=14.0}"
cargo fmt --all -- --check
cargo clippy --workspace --all-targets --all-features --locked --release -- -D warnings
cargo test --workspace --locked --release
typeset/test.sh
scripts/build.sh --tests
tests/distribution.sh
common=(-swift-version 5 -parse-as-library -target "$(uname -m)-apple-macos14.0" -module-cache-path .build/modules
    -import-objc-header mac/Bridge.h -L .build/check-service/release -lcoset_core mac/Coset/Bridge.swift)
wallet=(-D COSET_QA mac/Coset/{Account,AccountRecovery,RecoveryFile,Directory,Devices,PasswordAccount,PasswordSession}.swift)
swiftc "${common[@]}" "${wallet[@]}" tests/DirectorySmoke.swift -o .build/DirectorySmoke
swiftc "${common[@]}" "${wallet[@]}" tests/DeviceSmoke.swift -o .build/DeviceSmoke
swiftc "${common[@]}" "${wallet[@]}" tests/PasswordSmoke.swift -o .build/PasswordSmoke
swiftc "${common[@]}" "${wallet[@]}" tests/AccountRecoverySmoke.swift -o .build/AccountRecoverySmoke
.build/AccountRecoverySmoke
python3 -B tests/account_recovery.py
python3 -B tests/devices.py
python3 -B tests/passwords.py
python3 -B tests/operations.py
python3 -B tests/replicas.py
python3 -B tests/history.py
python3 -B tests/external.py
python3 -B tests/timeline.py
python3 -B tests/checkout.py
python3 -B tests/pull.py
python3 -B tests/shared_git.py
python3 -B tests/branches.py
python3 -B tests/merges.py
if command -v gpg >/dev/null && command -v gpgconf >/dev/null; then
    python3 -B tests/recovery.py
else
    echo "Install GnuPG to include the encrypted relay recovery drill." >&2
fi
swiftc "${common[@]}" mac/Coset/{SourceEdit,HistoryDiff}.swift tests/HistorySmoke.swift -o .build/HistorySmoke
.build/HistorySmoke
swiftc "${common[@]}" mac/Coset/{SourceEdit,ReviewText}.swift tests/ReviewSmoke.swift -o .build/ReviewSmoke
.build/ReviewSmoke
references=(mac/Coset/{SourceEdit,ReviewText,TeXPairs,EnvironmentEdit,TeXDeclarations,TeXReferences,BibTeX,CitationIndex,ReferenceIndex,PaperOutline,TeXPackages,CommandCatalog,CommandCompletion,LaTeXList,ParameterChoice,ReferenceReport}.swift)
for test in ReferenceSmoke CitationSmoke EnvironmentSmoke PackageSmoke CommandSmoke WritingSmoke; do
    swiftc "${common[@]}" "${references[@]}" "tests/$test.swift" -o ".build/$test"
    ".build/$test"
done
if [[ "${COSET_REFERENCE_BENCH:-0}" == 1 ]]; then
    swiftc "${common[@]}" "${references[@]}" -O -whole-module-optimization tests/ReferenceBench.swift -o .build/ReferenceBench
    .build/ReferenceBench
fi
swiftc "${common[@]}" mac/Coset/{Git,GitRemote}.swift tests/GitSmoke.swift -o .build/GitSmoke
.build/GitSmoke
typeset=".build/Checks/Typeset/$(uname -m)"
swiftc "${common[@]}" -I "$typeset" -L "$typeset" -lCosetTypeset tests/NativeSmoke.swift -o .build/NativeSmoke
COSET_PROFILE="$PWD/typeset/Sources/CosetTypeset/Typeset.sb" .build/NativeSmoke
swiftc "${common[@]}" mac/Coset/{VimConfiguration,VimText,TeXPairs,SourceEdit,VimSurround}.swift tests/VimSmoke.swift -o .build/VimSmoke
.build/VimSmoke
scripts/qa.sh --workspace
scripts/qa.sh --workspace --git
scripts/qa.sh --reading
COSET_QA_PASSWORDS=1 scripts/qa.sh --integration
COSET_QA_PROJECTS_ONLY=1 scripts/qa.sh --integration
COSET_TEST_SHARED_GIT=1 scripts/qa.sh --integration
scripts/qa.sh --integration
python3 -B tests/updater.py
python3 -B tests/linux_updater.py
