import sys, glob, os, random
root, n, out = sys.argv[1], int(sys.argv[2]), sys.argv[3]
rows = []
for t in sorted(glob.glob(os.path.join(root, "*", "*", "*.trans.txt"))):
    d = os.path.dirname(t)
    for line in open(t):
        uid, ref = line.strip().split(" ", 1)
        rows.append((uid, os.path.join(d, uid + ".flac"), ref))
random.Random(7).shuffle(rows)
rows = sorted(rows[:n])
with open(out, "w") as f:
    for r in rows:
        f.write("\t".join(r) + "\n")
print(len(rows), "rows ->", out)
