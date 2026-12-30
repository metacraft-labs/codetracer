# Digest and Failure Path fixture: the report asks for key "d" where the
# data has "c", so mean gets an empty group and divides by zero.  The cause
# (the key list in main) is two calls away from the symptom (mean).

def parse_row(line)
  key, value = line.split(",")
  [key, Integer(value)]
end

def load_rows(text)
  text.strip.split("\n").map { |line| parse_row(line) }
end

def split_by_key(rows, keys)
  groups = {}
  keys.each { |k| groups[k] = [] }
  rows.each do |k, v|
    groups[k] << v if groups.key?(k)
  end
  groups
end

def mean(values)
  total = values.sum
  n = values.length
  total / n
end

def summarize(groups)
  out = {}
  groups.each do |key, values|
    out[key] = mean(values)
  end
  out
end

def main
  # The clock seam: a fixed time when DIGEST_FAKE_NOW is set.
  now = ENV["DIGEST_FAKE_NOW"] ? Time.at(ENV["DIGEST_FAKE_NOW"].to_i).utc : Time.now.utc
  puts "report at #{now.strftime('%Y-%m-%d %H:%M')}"
  rows = load_rows("a,1\na,3\nb,4\nb,6\nc,7")
  keys = ["a", "b", "d"]
  groups = split_by_key(rows, keys)
  summarize(groups).each { |k, v| puts "#{k} #{v}" }
end

main
