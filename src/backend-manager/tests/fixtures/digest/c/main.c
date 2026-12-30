/* Digest and Failure Path fixture: the report asks for key 'd' where the
 * data has 'c', so mean() gets an empty group and its assertion fails.
 * The cause (the key list in main) is two calls away from the symptom. */
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

struct row { char key; int value; };

static int parse_value(const char *text) { return atoi(text); }

static int sum_group(const struct row *rows, int count, char key, int *n) {
  int total = 0;
  *n = 0;
  for (int i = 0; i < count; i++) {
    if (rows[i].key == key) {
      total += rows[i].value;
      *n += 1;
    }
  }
  return total;
}

static int mean(int total, int n) {
  assert(n > 0);
  return total / n;
}

static void summarize(const struct row *rows, int count, const char *keys, int nkeys) {
  for (int k = 0; k < nkeys; k++) {
    int n = 0;
    int total = sum_group(rows, count, keys[k], &n);
    printf("%c %d\n", keys[k], mean(total, n));
  }
}

int main(void) {
  /* The clock seam: a fixed time when DIGEST_FAKE_NOW is set. */
  const char *fake = getenv("DIGEST_FAKE_NOW");
  time_t now = fake ? (time_t)atol(fake) : time(NULL);
  char stamp[32];
  strftime(stamp, sizeof stamp, "%Y-%m-%d %H:%M", gmtime(&now));
  printf("report at %s\n", stamp);
  fflush(stdout);
  struct row rows[5] = {{'a', parse_value("1")}, {'a', parse_value("3")},
                        {'b', parse_value("4")}, {'b', parse_value("6")},
                        {'c', parse_value("7")}};
  const char keys[3] = {'a', 'b', 'd'};
  summarize(rows, 5, keys, 3);
  return 0;
}
