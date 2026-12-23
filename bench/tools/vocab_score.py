import json, sys, re
def load(p):
    return {json.loads(l)["id"]: json.loads(l)["hyp"] for l in open(p) if '"summary"' not in l}
norm = lambda t: " ".join("".join(c if c.isalnum() else " " for c in t.lower()).split())
base = load(sys.argv[1])
want = {"voc1": ["Claude"], "voc2": ["Claude", "Ollama"], "voc3": ["Next.js", "Vercel", "Cloudflare", "Supabase"],
        "voc4": ["Kyler Zheng", "SwiftUI", "WhisperKit"], "voc5": ["Claude"], "pos1": ["Xcode", "SwiftUI", "GitHub"], "pos2": ["Shopify", "Tailwind", "Postgres", "Supabase"], "pos3": ["Anthropic", "Claude", "Ollama"], "pos4": ["Tauri", "TypeScript", "Playwright"], "pos5": ["Stampforms", "Cloudflare"]}
cmds = {"cmd1": "cd downloads", "cmd2": "cd claude stuff", "cmd3": "initiate claude", "cmd4": "initiate jailbroken claude"}
for path in sys.argv[2:]:
    run = load(path); hit = tot = cmd_ok = cmd_tot = harm = 0; harms = []
    for k, hyp in run.items():
        sid = k.split("-")[0]
        if sid in want:
            for term in want[sid]:
                tot += 1; hit += term.lower() in hyp.lower()
            if sid == "voc1" and "claude code" in hyp.lower(): harm += 1; harms.append((k, hyp))
        elif sid in cmds:
            cmd_tot += 1; cmd_ok += norm(hyp) == cmds[sid]
            if norm(hyp) != cmds[sid] and norm(base[k]) == cmds[sid]: harm += 1; harms.append((k, hyp))
        elif hyp != base[k]:
            harm += 1; harms.append((k, hyp))
    print(f"{path.split('/')[-1]:30s} terms {hit}/{tot}  commands {cmd_ok}/{cmd_tot}  harmful-changes {harm}")
    for k, h in harms[:12]: print("      !", k, "->", h[:90])
