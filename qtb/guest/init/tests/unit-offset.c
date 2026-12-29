/*
 * unit-offset -- the distribution of qtb-init's clock offset (DESIGN.md
 * section 8). TEST ONLY. Calls random_offset() of ../src/qtb-init.c itself,
 * many times, which a start of the guest does once.
 *
 * Prints one PASS or FAIL line per check; exit status 1 if one failed.
 */
#define main qtb_init_main
#include "../src/qtb-init.c"
#undef main

#define DRAWS 1000000
#define BINS  20

static int failures;

static void check(bool ok, const char *what, long long value)
{
    printf("%s clock offset, %d draws: %s (%lld)\n", ok ? "PASS" : "FAIL", DRAWS, what, value);
    failures += !ok;
}

int main(void)
{
    int64_t ns, min = INT64_MAX, max = INT64_MIN;
    long bin[BINS] = { 0 }, digits[1000] = { 0 }, fewest = DRAWS, most = 0, digits_unused = 0;
    int i;

    for (i = 0; i < DRAWS; i++) {
        if (random_offset(&ns) < 0) {
            perror("FAIL random_offset");
            return 1;
        }
        min = ns < min ? ns : min;
        max = ns > max ? ns : max;
        if (ns < -1000000000 || ns > 1000000000)
            break;
        bin[(ns + 1000000000) / (2000000001 / BINS + 1)]++;
        digits[(ns + 1000000000) % 1000]++;
    }
    /* That a million draws leave the outer 0.1 ms empty has a chance of
     * e^-50. */
    check(min >= -1000000000 && min < -999900000, "the smallest is -1 s, or up to 0.1 ms above, in ns", min);
    check(max <= 1000000000 && max > 999900000, "the largest is +1 s, or up to 0.1 ms below, in ns", max);
    for (i = 0; i < BINS; i++) {
        fewest = bin[i] < fewest ? bin[i] : fewest;
        most = bin[i] > most ? bin[i] : most;
    }
    /* 50 000 expected in each twentieth, standard deviation 218. */
    check(fewest > 48500, "each twentieth of the range gets its share, fewest", fewest);
    check(most < 51500, "each twentieth of the range gets its share, most", most);
    /* 1 000 expected for each: an offset in whole microseconds or
     * milliseconds would leave 999 of 1 000 empty. */
    for (i = 0; i < 1000; i++)
        digits_unused += digits[i] < 500;
    check(digits_unused == 0, "nanosecond granularity: last three digits that are too rare", digits_unused);
    return failures != 0;
}
