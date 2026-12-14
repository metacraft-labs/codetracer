# Digest and Failure Path fixture: the report groups rows by key, and the
# caller asks for key "d" where the data has "c", so mean() gets an empty
# group and divides by zero.  The cause (the key list in main) is two calls
# away from the symptom (the division in mean).
import os
import time


def parse_row(line):
    key, value = line.split(",")
    return key, int(value)


def load_rows(text):
    return [parse_row(line) for line in text.strip().splitlines()]


def split_by_key(rows, keys):
    groups = {k: [] for k in keys}
    for k, v in rows:
        if k in groups:
            groups[k].append(v)
    return groups


def mean(values):
    total = sum(values)
    n = len(values)
    return total / n


def summarize(groups):
    out = {}
    for key, values in groups.items():
        out[key] = mean(values)
    return out


def main():
    # The clock seam: a fixed time when DIGEST_FAKE_NOW is set, so the
    # recording (and every digest built from it) is byte-stable.
    now = float(os.environ.get("DIGEST_FAKE_NOW") or time.time())
    print("report at", time.strftime("%Y-%m-%d %H:%M", time.gmtime(now)))
    rows = load_rows("a,1\na,3\nb,4\nb,6\nc,7")
    keys = ["a", "b", "d"]
    groups = split_by_key(rows, keys)
    for k, v in summarize(groups).items():
        print(k, v)


main()
