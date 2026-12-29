"""Local retrospective discrimination check. No pump access. No data written."""
import csv
import sys
from datetime import datetime
from math import exp

def load(path):
    with open(path, encoding="utf-8-sig") as f:
        for row in csv.DictReader(f):
            sport = row["Activity name"]
            if sport not in {"Walking", "Weightlifting"}:
                continue
            try:
                start = datetime.fromisoformat(row["Workout start time"] + row["Cycle timezone"].removeprefix("UTC"))
                mean = float(row["Average HR (bpm)"])
                peak = float(row["Max HR (bpm)"])
                minutes = float(row["Duration (min)"])
            except ValueError:
                continue
            yield start, int(sport == "Weightlifting"), [1, (mean-110)/20, (peak-145)/25, (minutes-45)/40]

def probability(weights, x):
    z = sum(a*b for a,b in zip(weights, x))
    return 1/(1+exp(-max(-40,min(40,z))))

def check(rows):
    rows = sorted(rows)
    cutoff = rows[len(rows)*7//10][0].date()
    train = [r for r in rows if r[0].date() < cutoff]
    test = [r for r in rows if r[0].date() >= cutoff]
    print("Unique sessions, train, test, cutoff", len(rows),len(train),len(test),cutoff)
    for n in (2, 3, 4):
        weights = [0.0]*n
        for _ in range(250):
            sums = [0.0]*n
            for _,y,x in train:
                delta = y-probability(weights,x)
                for i in range(n):
                    sums[i] += delta*x[i]
            weights = [w+0.15*g/len(train) for w,g in zip(weights,sums)]
        predicted = [(y,probability(weights,x)) for _,y,x in test]
        recall = [sum(int(p>=0.5)==k for y,p in predicted if y==k)/sum(y==k for y,p in predicted) for k in (0,1)]
        certain = [(y,p) for y,p in predicted if p<=0.2 or p>=0.8]
        print(["mean","mean + peak","mean + peak + duration"][n-2], "balanced accuracy", round(sum(recall)/2,3),
              "walk/lift recall", [round(v,3) for v in recall], "high confidence correct/selected",
              sum(int(p>=0.5)==y for y,p in certain), len(certain))

if __name__ == "__main__":
    check(list({date:(date,y,x) for date,y,x in load(sys.argv[1])}.values()))
