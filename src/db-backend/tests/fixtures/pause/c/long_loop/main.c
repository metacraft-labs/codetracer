/* A program whose replay takes seconds between its first statement and its
 * last: the loop runs long enough that a `continue` to the breakpoint after
 * it is still running when the test sends DAP `pause`. */
#include <stdio.h>

static volatile unsigned long sink;

int main(void) {
    unsigned long total = 0;
    for (unsigned long i = 0; i < 3000000000UL; i++) {
        total += i ^ (i >> 3);
        sink = total;
    }
    printf("total %lu\n", total); /* after the loop */
    return 0;
}
