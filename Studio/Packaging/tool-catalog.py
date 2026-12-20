import base64
import json
import sys
from pathlib import Path


root = Path(sys.argv[1])
skills = []
cards = []
for manifest in sorted(root.glob("*/manifest.json")):
    skill = json.loads(manifest.read_text(encoding="utf-8"))
    tools = skill.get("tools", [])
    artifact = skill.get("artifact")
    # Match ActiveSkill.renderer and SkillRuntime.directIDs. A self-rendered
    # result is internal UI, never a function the language model can call.
    if any(tool.get("render") == "self" for tool in tools):
        artifact = None
    direct = tools and all(tool.get("expose") == "direct" for tool in tools)
    if direct and not artifact and not skill.get("servers") and not skill.get("uses"):
        continue
    instant = bool(artifact and artifact.get("instant"))
    path = manifest.with_name("skill.md")
    instructions = path.read_bytes().decode("utf-8") if path.is_file() else ""
    scoped = (artifact and not instant and not skill.get("servers") and not tools
              and not skill.get("uses") and len(instructions.encode("utf-8")) <= 2048)
    opens = [t["native"] for t in tools if "native" in t and t.get("expose") != "direct"]
    if artifact and not instant:
        opens.append(artifact["tool"])
    skills.append({"id": manifest.parent.name, "title": skill["title"], "summary": skill["description"],
                   "opens": opens, "instant": instant,
                   "instructions": "" if scoped else instructions})
    if not artifact:
        continue
    cards.append({
        "name": artifact["tool"],
        "instructions": instructions if scoped else None,
        "description": artifact.get("description", skill["description"]),
        "schema": artifact["schema"],
        "instant": artifact.get("instant", False),
    })

if not skills or not cards:
    raise SystemExit(f"No bundled skill or card declarations found in {root}")

payload = json.dumps({"skills": skills, "cards": cards}, ensure_ascii=False, allow_nan=False)
encoded = base64.b64encode(payload.encode("utf-8")).decode("ascii")
print(f'let studioBundledToolCatalog = "{encoded}"')
