/*
 * Host test for the LP core SML reader: sml.c (parser) and main.c (values,
 * secIndex, history ring), compiled natively. See run_host_test.sh.
 *
 * usage: host_test [-d hist.bin] <telegram .hex files or dirs>...
 *   Each .hex file holds one telegram per line (hex). Every telegram must
 *   parse to SML_FINAL with no bad byte, every numeric OBIS entry must be
 *   reported exactly once, and the secIndex is printed. Files named in
 *   EXPECT below are also checked against known values.
 */
#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define LP_SML_HOST_TEST
#include "../main/lp_core/main.c"

unsigned host_wakeups;

static int failures;
#define CHECK(c, ...)                         \
    do                                        \
    {                                         \
        if (!(c))                             \
        {                                     \
            failures++;                       \
            printf("FAIL %s:%d: ", __FILE__, __LINE__); \
            printf(__VA_ARGS__);              \
            printf("\n");                     \
        }                                     \
    } while (0)

static int hexb(const char *h, uint8_t *o, int max)
{
    int n = 0;
    while (h[0] && h[1] && n < max)
    {
        unsigned v;
        if (sscanf(h, "%2x", &v) != 1)
            break;
        o[n++] = (uint8_t)v;
        h += 2;
    }
    return n;
}

typedef struct
{
    uint8_t b[1024];
    int n;
    char name[128];
} Telegram;

static Telegram tg[256];
static int ntg;

static void load_file(const char *path)
{
    FILE *f = fopen(path, "r");
    if (!f)
    {
        printf("cannot open %s\n", path);
        failures++;
        return;
    }
    char line[4096];
    int k = 0;
    const char *base = strrchr(path, '/') ? strrchr(path, '/') + 1 : path;
    while (fgets(line, sizeof line, f) && ntg < 256)
    {
        if (strlen(line) < 16)
            continue;
        Telegram *t = &tg[ntg++];
        t->n = hexb(line, t->b, sizeof t->b);
        snprintf(t->name, sizeof t->name, k ? "%s#%d" : "%s", base, k + 1);
        k++;
    }
    fclose(f);
}

static void load_arg(const char *a)
{
    DIR *d = opendir(a);
    if (!d)
    {
        load_file(a);
        return;
    }
    struct dirent *e;
    char *names[256];
    int n = 0;
    while ((e = readdir(d)) && n < 256)
        if (strstr(e->d_name, ".hex"))
            names[n++] = strdup(e->d_name);
    closedir(d);
    /* sorted, so consecutive captures stay in order */
    for (int i = 0; i < n; i++)
        for (int j = i + 1; j < n; j++)
            if (strcmp(names[j], names[i]) < 0)
            {
                char *t = names[i];
                names[i] = names[j];
                names[j] = t;
            }
    for (int i = 0; i < n; i++)
    {
        char p[1024];
        snprintf(p, sizeof p, "%s/%s", a, names[i]);
        load_file(p);
        free(names[i]);
    }
}

/* ------------------------------------------------------------------ */
/* Part A: the parser on every telegram                                */
/* ------------------------------------------------------------------ */

typedef struct
{
    const char *file;
    const char *obis;
    int64_t raw;
    int scaler;
    int unit;
} Expect;

static const Expect EXPECT[] = {
    {"ehz.hex", "0100010800ff", 29930, -1, 30},
    {"ehz.hex", "0100010801ff", 1234567, -1, 30},
    {"ehz.hex", "0100010802ff", 0, -1, 30},
    {"ehz.hex", "01000f0700ff", 12133, -1, 27},
    {"as2020-dummy-1.hex", "0100010800ff", 52376769, -2, 30},
    {"as2020-dummy-1.hex", "0100020800ff", 9532364, -2, 30},
    {"as2020-dummy-1.hex", "0100100700ff", 224, -1, 27},
    {"as2020-dummy-2.hex", "0100100700ff", 221, -1, 27},
    {"as2020-dummy-3.hex", "0100100700ff", 225, -1, 27},
};
static const struct
{
    const char *file;
    uint32_t sec;
} EXPECT_SEC[] = {
    {"ehz.hex", 0x069efa83},
    {"as2020-dummy-1.hex", 40513042},
    {"as2020-dummy-2.hex", 40513043},
    {"as2020-dummy-3.hex", 40513044},
};

static void hex6(const uint8_t *o, char *s)
{
    for (int k = 0; k < 6; k++)
        snprintf(s + 2 * k, 3, "%02x", o[k]);
}

static void parse_one(const Telegram *t)
{
    char seen[16][13];
    int nseen = 0, finals = 0, bad = 0;
    uint32_t sec = 0;
    bool has_sec = false;
    printf("%-34s %3d B:", t->name, t->n);
    for (int i = 0; i < t->n; i++)
    {
        sml_states_t s = smlState(t->b[i]);
        if (s == SML_LISTEND)
        {
            unsigned char obis[6], unit;
            signed char sc;
            int64_t raw;
            if (smlOBISRaw(obis, &unit, &sc, &raw) && unit)
            {
                char h[13];
                hex6(obis, h);
                for (int k = 0; k < nseen; k++)
                    CHECK(strcmp(seen[k], h) != 0, "%s: %s reported twice", t->name, h);
                if (nseen < 16)
                    strcpy(seen[nseen++], h);
                printf(" %s=%lld e%d u%d", h, (long long)raw, sc, unit);
                for (size_t e = 0; e < sizeof EXPECT / sizeof *EXPECT; e++)
                    if (!strcmp(EXPECT[e].file, t->name) && !strcmp(EXPECT[e].obis, h))
                        CHECK(EXPECT[e].raw == raw && EXPECT[e].scaler == sc && EXPECT[e].unit == unit,
                              "%s %s: got %lld e%d u%d", t->name, h, (long long)raw, sc, unit);
            }
        }
        else if (s == SML_UNEXPECTED || s == SML_CHECKSUM_ERROR)
            bad++;
        else if (s == SML_FINAL)
        {
            finals++;
            has_sec = smlSecIndex(&sec);
        }
    }
    if (has_sec)
        printf(" secIndex=%u", sec);
    else
        printf(" (no secIndex)");
    printf("\n");
    CHECK(finals == 1, "%s: %d SML_FINAL", t->name, finals);
    CHECK(bad == 0, "%s: %d bad states", t->name, bad);
    CHECK(nseen > 0, "%s: no numeric entry", t->name);
    for (size_t e = 0; e < sizeof EXPECT_SEC / sizeof *EXPECT_SEC; e++)
        if (!strcmp(EXPECT_SEC[e].file, t->name))
            CHECK(has_sec && sec == EXPECT_SEC[e].sec, "%s: secIndex %u", t->name, sec);
    /* every expected entry was found */
    for (size_t e = 0; e < sizeof EXPECT / sizeof *EXPECT; e++)
        if (!strcmp(EXPECT[e].file, t->name))
        {
            bool f = false;
            for (int k = 0; k < nseen; k++)
                f |= !strcmp(seen[k], EXPECT[e].obis);
            CHECK(f, "%s: %s missing", t->name, EXPECT[e].obis);
        }
}

/* ------------------------------------------------------------------ */
/* Part B: main.c values + history ring                                 */
/* ------------------------------------------------------------------ */

int main(int argc, char **argv)
{
    const char *dump = NULL;
    for (int i = 1; i < argc; i++)
    {
        if (!strcmp(argv[i], "-d") && i + 1 < argc)
            dump = argv[++i];
        else
            load_arg(argv[i]);
    }
    printf("== parser: %d telegrams\n", ntg);
    for (int i = 0; i < ntg; i++)
        parse_one(&tg[i]);
    (void)dump;
    printf(failures ? "%d FAILED\n" : "all passed\n", failures);
    return failures ? 1 : 0;
}
