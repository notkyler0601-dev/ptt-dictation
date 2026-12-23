import sys, json, collections
import jiwer
from whisper_normalizer.english import EnglishTextNormalizer
norm = EnglishTextNormalizer()
for path in sys.argv[1:]:
    refs, hyps, lat, summ = [], [], [], None
    for line in open(path):
        r = json.loads(line)
        if r.get("summary"): summ = r; continue
        ref, hyp = norm(r["ref"]), norm(r["hyp"])
        if not ref: continue
        refs.append(ref); hyps.append(hyp if hyp else "")
        lat.append((r["dur"], r["latency"]))
    out = jiwer.process_words(refs, hyps)
    n = sum(len(r.split()) for r in refs)
    wrong = sum(1 for a, b in zip(refs, hyps) if a != b)
    short = sorted(l for d, l in lat if d < 6); long_ = sorted(l for d, l in lat if d >= 12)
    med = lambda xs: xs[len(xs)//2] if xs else float("nan")
    print(f"{path.split('/')[-1]:28s} WER {out.wer*100:5.2f}%  sub {out.substitutions:3d} del {out.deletions:3d} ins {out.insertions:3d} / {n} words  clips-with-error {wrong:3d}/{len(refs)}  median {summ['latency_median']*1000:5.0f} ms  p95 {summ['latency_p95']*1000:5.0f} ms  <6s {med(short)*1000:4.0f} ms  >12s {med(long_)*1000:4.0f} ms  mem {summ['footprint_mb']:.0f} MB")
