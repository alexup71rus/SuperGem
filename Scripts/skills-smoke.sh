#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
build_dir="$(mktemp -d)"
trap 'rm -rf "$build_dir"' EXIT
xcrun swiftc -swift-version 5 \
  SuperGem/Core/Contracts.swift \
  SuperGem/Skills/SkillDraft.swift SuperGem/Skills/QuizDeck.swift SuperGem/Skills/SkillLibrary.swift SuperGem/Skills/SkillSchema.swift \
  SuperGem/Skills/SkillTools.swift \
  Tests/SkillsSmoke.swift -o "$build_dir/skills-smoke"
"$build_dir/skills-smoke" "$PWD/SuperGem/Skills/Bundled" "$@"
