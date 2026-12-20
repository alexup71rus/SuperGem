#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
fw="$PWD/Vendor/llama.xcframework/macos-arm64_x86_64"
[[ -d "$fw/llama.framework" ]] || { echo 'Сначала подготовьте llama.cpp через Scripts/bootstrap.sh' >&2; exit 1; }
mkdir -p .build/Studio
catalog_temp="$(mktemp -d .build/Studio/catalog.XXXXXX)"
catalog_source="$catalog_temp/BundledToolCatalog.swift"
trap 'rm -f "$catalog_source"; rmdir "$catalog_temp"' EXIT
python3 Studio/Packaging/tool-catalog.py SuperGem/Skills/Bundled > "$catalog_source"
sources=(SuperGem/Core/{Contracts,ModelCatalog,ChatReplay}.swift SuperGem/Skills/{SkillSchema,SkillLibrary,NativeSkillTools}.swift
         SuperGem/Tools/ToolHub.swift SuperGem/Engines/Local*.swift "$catalog_source" Studio/{Core,Engine,Training}/*.swift)
flags=(-swift-version 5 -parse-as-library -target arm64-apple-macos15.0 -Xcc -DACCELERATE_NEW_LAPACK -D SUPERGEM_STUDIO -F "$fw" -framework llama -j 4)
case "${1:-}" in
  tests) swiftc "${flags[@]}" -O -D STUDIO_AUDIT -Xlinker -rpath -Xlinker "$fw" "${sources[@]}" Studio/App/{StudioState,TrainingSetup,Computation}.swift Studio/Tests/*.swift -o .build/Studio/tests ;;
  ui-check) swiftc "${flags[@]}" -typecheck "${sources[@]}" Studio/App/*.swift ;;
  window-test) swiftc "${flags[@]}" -O -D STUDIO_PREVIEW -Xlinker -rpath -Xlinker '@executable_path/../Frameworks' "${sources[@]}" Studio/App/*.swift Studio/Tests/{WindowChecks,PhoneChatTests}.swift -o .build/Studio/WindowChecks ;;
  check) swiftc "${flags[@]}" -typecheck "${sources[@]}" ;;
  app) swiftc "${flags[@]}" -O -Xlinker -rpath -Xlinker '@executable_path/../Frameworks' "${sources[@]}" Studio/App/*.swift -o .build/Studio/SuperGemStudio ;;
  *) echo 'Usage: compile.sh check | ui-check | tests | app | window-test' >&2; exit 1 ;;
esac
