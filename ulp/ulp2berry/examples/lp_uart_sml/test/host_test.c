/*
 * Host test for the LP core SML reader: sml.c (parser) and main.c (values,
 * secIndex, history ring), compiled natively. See run_host_test.sh.
 *
 * usage: host_test [-d hist.bin] <telegram .hex files or dirs>...
 *   Each .hex file holds one telegram per line (hex). Every telegram must
 *   parse to SML_FINAL with no bad byte, every numeric OBIS entry must be
 *   reported exactly once, and the secIndex is printed. Files named in
 *   EXPECT below are also checked against known values. Then the history
 *   ring is exercised with the repo's AS2020-like and eHZ telegrams.
 *   -d writes the final ring (struct Hist) for the Berry drain test.
 */
#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define LP_SML_HOST_TEST
#include "../main/lp_core/main.c"

unsigned host_wakeups;
uint64_t host_ticks;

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

static const Telegram *find(const char *name)
{
    for (int i = 0; i < ntg; i++)
        if (!strcmp(tg[i].name, name))
            return &tg[i];
    printf("telegram %s not loaded\n", name);
    exit(2);
}

static uint32_t now_lt;
static void at(uint32_t lt)
{
    now_lt = lt;
    host_ticks = (uint64_t)lt << 8;
    hist_poll(lt);
}

static void feed(const Telegram *t)
{
    for (int i = 0; i < t->n; i++)
        process_byte(t->b[i]);
}

static uint32_t slots(void) { return hist.geom & 0xffff; }
static uint32_t recb(void) { return (hist.geom >> 16) & 0xff; }
static uint32_t ncols(void) { return hist.geom >> 24; }
static const uint8_t *rec(uint32_t seq) { return &hist.data[(seq % slots()) * recb()]; }
static uint32_t rd32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }
static int16_t rd16(const uint8_t *p) { return (int16_t)(p[0] | p[1] << 8); }

static void print_rec(uint32_t seq)
{
    const uint8_t *r = rec(seq);
    printf("  rec %u: seq8=%u flags=%02x t=%u", seq, r[0], r[1], rd32(r + 2));
    const uint8_t *p = r + HIST_REC_HDR;
    for (uint32_t c = 0; c < ncols(); c++)
    {
        if (hist.col[c].mode == HM_COUNTER)
        {
            printf(" c%u:%d", c, (int32_t)rd32(p));
            p += 4;
        }
        else
        {
            printf(" p%u:%d/%d/%d", c, rd16(p), rd16(p + 2), rd16(p + 4));
            p += 6;
        }
    }
    printf("\n");
}

static void test_history(void)
{
    const Telegram *a1 = find("as2020-dummy-1.hex"), *a2 = find("as2020-dummy-2.hex"),
                   *a3 = find("as2020-dummy-3.hex"), *ehz = find("ehz.hex");
    hist.magic = HIST_MAGIC;
    at(1000);

    /* defaults: 1.8.0 Wh, 2.8.0 Wh, 16.7.0 W scaler 0, all mode auto */
    hist.interval_lt = 100;
    hist.wake_at = 78;
    hist.cmd = HCMD_START;
    at(1000);
    CHECK(hist.cmd == 0 && (hist.flags & HFL_RUNNING), "ring not started");
    CHECK(ncols() == 3 && recb() == 6 + 4 + 4 + 6, "geometry: %u cols, %u B", ncols(), recb());
    printf("ring: %u slots of %u B (%u records), %u B data, header %zu B\n", slots(), recb(), slots() - 1,
           (unsigned)HIST_DATA_BYTES, sizeof(Hist) - HIST_DATA_BYTES);
    CHECK(hist.col[0].mode == HM_COUNTER && hist.col[2].mode == HM_PROFILE, "auto modes");

    at(1010);
    feed(a1);
    CHECK(obis_raw[0] == 52376769 && obis_scalers[0] == -2, "1.8.0 raw %lld", (long long)obis_raw[0]);
    CHECK(obis_raw[2] == 224 && obis_scalers[2] == -1, "16.7.0 raw %lld", (long long)obis_raw[2]);
    CHECK(sml_sec_index == 40513042 && sml_sec_flags == 3 && sml_sec_lt == 1010, "secIndex");
    at(1020);
    /* a bad CRC must not count */
    {
        Telegram bad = *a2;
        bad.b[200] ^= 1;
        uint32_t fc = sml_frame_count;
        feed(&bad);
        CHECK(sml_frame_count == fc && sml_crc_error_count == 1, "bad CRC counted as good");
    }
    feed(a2);
    at(1030);
    feed(a3);
    at(1100); /* interval end */
    CHECK(hist.write_seq == 1, "write_seq %u", hist.write_seq);
    print_rec(0);
    {
        const uint8_t *r = rec(0);
        CHECK(r[1] == (HF_FIRST | HF_SEC), "rec0 flags %02x", r[1]);
        CHECK(rd32(r + 2) == 40513044, "rec0 t %u", rd32(r + 2));
        CHECK((int32_t)rd32(r + 6) == 52376770 - 52376769, "rec0 1.8.0 delta"); /* +0.01 Wh in a2 */
        CHECK(hist.col[0].scaler == -2 && hist.col[0].base_lo == 52376769 && hist.col[0].base_hi == 0, "1.8.0 base");
        /* 22.4 / 22.1 / 22.5 W at scaler 0 -> 22, 22, 23 */
        CHECK(rd16(r + 14) == 22 && rd16(r + 16) == 22 && rd16(r + 18) == 23, "rec0 power %d/%d/%d", rd16(r + 14),
              rd16(r + 16), rd16(r + 18));
    }

    /* an interval without telegrams */
    at(1200);
    print_rec(1);
    CHECK(rec(1)[1] == HF_NODATA && rd32(rec(1) + 2) == 1200, "rec1 flags %02x t %u", rec(1)[1], rd32(rec(1) + 2));
    CHECK(rd16(rec(1) + 14) == HIST_NO_I16, "rec1 power must be 'no data'");

    at(1210);
    obis_raw[0] = 0; /* poison: must be overwritten by the next telegram */
    feed(a3);
    CHECK(obis_raw[0] == 52376770, "1.8.0 after a3");
    /* eHZ: 1.8.0 comes with scaler -1 -> the counter column can't use it */
    at(1250);
    feed(ehz);
    CHECK(obis_scalers[0] == -1 && obis_raw[0] == 29930, "eHZ 1.8.0");
    at(1300);
    print_rec(2);
    CHECK(rec(2)[1] & HF_SCALER, "rec2 must flag the scaler change");
    CHECK((int32_t)rd32(rec(2) + 6) == HIST_NO_I32, "rec2 1.8.0 must be 'no value'");
    CHECK(rd32(rec(2) + 2) == 0x069efa83 && (rec(2)[1] & HF_SEC), "rec2 t = eHZ secIndex");

    /* overflow + wake: 120 more intervals without a drain */
    feed(a1); /* 1.8.0 back to scaler -2 */
    unsigned w0 = host_wakeups;
    for (int k = 0; k < 120; k++)
    {
        feed(k & 1 ? a2 : a1);
        at(now_lt + 100);
    }
    uint32_t cap = slots() - 1;
    printf("after 123 records: write %u drop %u overflows %u wakes %u (cap %u)\n", hist.write_seq, hist.drop_seq,
           hist.overflows, host_wakeups - w0, cap);
    CHECK(hist.write_seq == 123, "write_seq %u", hist.write_seq);
    CHECK(hist.overflows == 123 - cap && hist.drop_seq == 123 - cap, "overflow count");
    CHECK(host_wakeups - w0 == 123 - 77, "wakes %u", host_wakeups - w0);
    CHECK(hist.wakes == host_wakeups, "wake counter");
    /* every kept record and the reference before the oldest one are intact */
    for (uint32_t s = hist.drop_seq - 1; s < hist.write_seq; s++)
        CHECK(rec(s)[0] == (uint8_t)s, "record %u overwritten", s);

    /* drain: consumer catches up, no more wakes, no more drops */
    hist.read_seq = hist.write_seq;
    w0 = host_wakeups;
    uint32_t ov = hist.overflows;
    for (int k = 0; k < 10; k++)
    {
        feed(a3);
        at(now_lt + 100);
    }
    CHECK(host_wakeups == w0 && hist.overflows == ov, "drain did not stop wake/overflow");

    /* restart with 2.8.0 off and power as counter (mode 2) */
    obis_hist_mode[1] = HM_OFF;
    hist.cmd = HCMD_START;
    at(now_lt + 1);
    CHECK(ncols() == 2 && hist.write_seq == 0 && hist.epoch == 2, "restart: %u cols", ncols());
    obis_hist_mode[1] = HM_AUTO;
    hist.cmd = HCMD_START;
    at(now_lt + 1);
}

static uint16_t x25(const uint8_t *b, int from, int to)
{
    uint16_t crc = 0xffff;
    for (int i = from; i <= to; i++)
    {
        crc ^= b[i];
        for (int k = 0; k < 8; k++)
            crc = (crc & 1) ? (crc >> 1) ^ 0x8408 : crc >> 1;
    }
    return crc ^ 0xffff;
}

/* the AS2020-like telegram with another secIndex and, if imp >= 0, import
 * (0.01 Wh) and power (0.1 W) (offsets as in lp_uart_sml.be
 * as2020_telegram), CRCs recomputed */
static Telegram as2020_mk(const Telegram *t, uint32_t sec, int64_t imp, int pw)
{
    Telegram o = *t;
    for (int k = 0; k < 4; k++)
        o.b[58 + k] = o.b[112 + k] = (uint8_t)(sec >> (24 - 8 * k));
    if (imp >= 0)
    {
        for (int k = 0; k < 4; k++)
            o.b[176 + k] = (uint8_t)(imp >> (24 - 8 * k));
        o.b[215] = (uint8_t)(pw >> 8), o.b[216] = (uint8_t)pw;
    }
    uint16_t c = x25(o.b, 8, 63);
    o.b[65] = c & 0xff, o.b[66] = c >> 8;
    c = x25(o.b, 68, 219);
    o.b[221] = c & 0xff, o.b[222] = c >> 8;
    c = x25(o.b, 0, 253);
    o.b[254] = c & 0xff, o.b[255] = c >> 8;
    return o;
}

/* Berry moves the interval end onto the UTC grid through first_end_lt */
static void test_align(void)
{
    memset(obis_hist_mode, 0, sizeof obis_hist_mode);
    hist.interval_lt = 100;
    hist.first_end_lt = 0;
    hist.cmd = HCMD_START;
    at(5000);
    CHECK(hist.next_end_lt == 5100, "start without first end: now + interval");
    hist.first_end_lt = 5130;
    at(5010);
    CHECK(hist.next_end_lt == 5130 && hist.first_end_lt == 0, "end moved ahead, word cleared");
    hist.first_end_lt = 5000;
    at(5020);
    CHECK(hist.next_end_lt == 5130 && hist.first_end_lt == 0, "end in the past ignored, word cleared");
    hist.first_end_lt = 5020 + 250;
    at(5020);
    CHECK(hist.next_end_lt == 5130, "end more than 2 intervals ahead ignored");
    uint32_t w = hist.write_seq;
    at(5130);
    CHECK(hist.write_seq == w + 1 && hist.next_end_lt == 5230, "closes at the moved end");
}

/* A small known ring for the Berry drain test (test/berry/test_hist.be):
 * 1 LP time unit = 1 s, interval 100. rec0: AS2020 x3 (1.8.0 +0.01 Wh,
 * power 22.4/22.1/22.5 W), rec1: no telegram, rec2: AS2020 #1 again (values),
 * its secIndex moved on with the time. */
static void dump_scenario(const char *path)
{
    const Telegram *a1 = find("as2020-dummy-1.hex"), *a2 = find("as2020-dummy-2.hex"),
                   *a3 = find("as2020-dummy-3.hex");
    memset(obis_hist_mode, 0, sizeof obis_hist_mode);
    hist.interval_lt = 100;
    hist.interval_s = 100;
    hist.wake_at = 0;
    hist.first_end_lt = 1100;
    hist.cmd = HCMD_START;
    at(1000);
    at(1097);
    feed(a1);
    at(1098);
    feed(a2);
    at(1099);
    feed(a3);
    at(1100);
    at(1200);
    at(1250);
    Telegram a1b = as2020_mk(a1, 40513044 + (1250 - 1099), -1, 0);
    uint32_t fc = sml_frame_count;
    feed(&a1b);
    CHECK(sml_frame_count == fc + 1 && sml_sec_index == 40513195, "patched telegram (CRCs)");
    at(1300);
    for (uint32_t k = 0; k < hist.write_seq; k++)
        print_rec(k);
    FILE *f = fopen(path, "wb");
    fwrite(&hist, sizeof hist, 1, f);
    fclose(f);
    char jp[1024];
    snprintf(jp, sizeof jp, "%s.json", path);
    f = fopen(jp, "w");
    fprintf(f, "{\"sec\":%u,\"sec_lt\":%u,\"sec_flags\":%u,\"now\":%u,\"words\":%zu}\n", sml_sec_index, sml_sec_lt,
            sml_sec_flags, hist.now_lt, sizeof hist / 4);
    fclose(f);
}

/* A day for the LoRaWAN round-trip test (test/berry/test_lora.be): 1 LP
 * unit = 1 s, 15 min interval, an AS2020 telegram every 60 s with power
 * 20..56 W (integrated into 1.8.0), 22 h, no telegrams from 6:00 to 8:00. */
static void dump_day(const char *path)
{
    const Telegram *a1 = find("as2020-dummy-1.hex");
    memset(obis_hist_mode, 0, sizeof obis_hist_mode);
    hist.interval_lt = 900;
    hist.interval_s = 900;
    hist.wake_at = 0;
    hist.first_end_lt = 100000 + 900;
    hist.cmd = HCMD_START;
    at(100000);
    int64_t imp = 52376769;
    int64_t rem = 0; /* 0.1 W*s not yet in imp */
    for (uint32_t t = 100030; t < 100000 + 22 * 3600; t += 60)
    {
        int pw = 200 + (int)((t / 60) % 37) * 10;
        rem += (int64_t)pw * 60;
        imp += rem / 360;          /* 0.01 Wh = 3.6 Ws = 36 (0.1 W*s) */
        rem %= 360;
        uint32_t h = (t - 100000) / 3600;
        at(t);
        if (h >= 6 && h < 8)
            continue;
        Telegram x = as2020_mk(a1, 40000000 + t, imp, pw);
        feed(&x);
    }
    at(100000 + 22 * 3600 + 1);
    printf("day: %u records, overflows %u\n", hist.write_seq, hist.overflows);
    FILE *f = fopen(path, "wb");
    fwrite(&hist, sizeof hist, 1, f);
    fclose(f);
    char jp[1024];
    snprintf(jp, sizeof jp, "%s.json", path);
    f = fopen(jp, "w");
    fprintf(f, "{\"sec\":%u,\"sec_lt\":%u,\"sec_flags\":%u,\"now\":%u,\"words\":%zu}\n", sml_sec_index, sml_sec_lt,
            sml_sec_flags, hist.now_lt, sizeof hist / 4);
    fclose(f);
}

int main(int argc, char **argv)
{
    const char *dump = NULL, *day = NULL;
    for (int i = 1; i < argc; i++)
    {
        if (!strcmp(argv[i], "-d") && i + 1 < argc)
            dump = argv[++i];
        else if (!strcmp(argv[i], "-D") && i + 1 < argc)
            day = argv[++i];
        else
            load_arg(argv[i]);
    }
    printf("== parser: %d telegrams\n", ntg);
    for (int i = 0; i < ntg; i++)
        parse_one(&tg[i]);
    printf("== history ring\n");
    test_history();
    test_align();
    if (dump)
        dump_scenario(dump);
    if (day)
        dump_day(day);
    printf(failures ? "%d FAILED\n" : "all passed\n", failures);
    return failures ? 1 : 0;
}
