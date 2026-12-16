/*
 * SPDX-FileCopyrightText: 2023 Espressif Systems (Shanghai) CO LTD
 *
 * SPDX-License-Identifier: Apache-2.0
 */

#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include "ulp_lp_core_utils.h"
#include "ulp_lp_core_uart.h"
#include "ulp_lp_core_lp_timer_shared.h"
#ifndef LP_SML_HOST_TEST
#include "hal/uart_ll.h"
#endif
#include "sml.h"

/* Layout/protocol version of the Berry <-> LP interface ("SML" + 4).
 * Berry checks it (plus the code itself) before attaching to a running core.
 * 3: raw int64 values, history ring, secIndex. 4: + RX inversion. */
#define LP_SML_VERSION 0x534D4C04u
/* Variables the HP core reads or writes (ulp_* symbols): visible outside the
 * LTO unit, so they keep their symbols and the compiler never assumes it sees
 * every access (the HP core writes obis_configs, obis_hist_mode, hist.cmd, ...) */
#ifdef __clang__ /* host test */
#define LP_SHARED __attribute__((used))
#else
#define LP_SHARED __attribute__((used, externally_visible))
#endif

LP_SHARED volatile const uint32_t lp_sml_version = LP_SML_VERSION;

/* +1 per pass of the main loop: Berry reads it twice to see the core runs */
LP_SHARED uint32_t lp_heartbeat = 0;
/* Written by Berry right after ULP.load/run (UTC seconds, 0 = unknown);
 * the LP core never touches it. Tells how long this binary has been running. */
LP_SHARED volatile uint32_t lp_load_stamp = 0;
/* LP address of the end of the static data (= lowest stack address). main()
 * paints the free stack with LP_STACK_PAINT; Berry finds the high-water mark. */
LP_SHARED uint32_t lp_stack_floor = 0;
#define LP_STACK_PAINT 0x5354414Bu /* "STAK" */

/* RX signal inversion (many IR read heads drive TX inverted). Berry writes
 * lp_uart_invert (bit 0 = invert RX); the main loop compares it with the
 * LP UART's rxd_inv bit and sets the bit when they differ, so it can change
 * at any time and is re-applied after the HP side re-inits the UART
 * (lp_core_uart_init has no inversion option). lp_uart_inv_state = the
 * rxd_inv bit as read back from the register (bit 8: seen by the LP core). */
LP_SHARED uint32_t lp_uart_invert = 0;
LP_SHARED uint32_t lp_uart_inv_state = 0;

LP_SHARED uint32_t sml_unexpected_count = 0;   /* bad bytes since the last good telegram */
LP_SHARED uint32_t sml_unexpected_total = 0;   /* bad bytes since load */
LP_SHARED uint32_t sml_crc_error_count = 0;    /* telegrams rejected for a bad CRC */
/* Incremented after every telegram whose CRC was OK and whose values were
 * committed to obis_raw[]. Berry can use it to tell fresh from stale data. */
LP_SHARED uint32_t sml_frame_count = 0;

/* Meter time: secIndex (SML_Time CHOICE 1: seconds counter of the meter,
 * +1 per telegram on the AS2020) of the last good telegram that had one */
LP_SHARED uint32_t sml_sec_index = 0;
/* LP time (LP timer ticks >> 8) when that telegram was committed */
LP_SHARED uint32_t sml_sec_lt = 0;
/* bit 0: the last good telegram had a secIndex, bit 1: one was seen since load */
LP_SHARED uint32_t sml_sec_flags = 0;

typedef struct
{
    unsigned char OBIS[6];
    uint8_t unit;
    int8_t scaler;
} MeterConfig;

#define NUM_OBIS_CONFIGS 10

/* The table is scanned up to the first entry with unit == 0 (or the end).
 * Defaults (no JSON file yet): import/export total and signed power, which
 * most SML meters send (eHZ, AS2020, ISKRA, ...). obis_configs must stay the
 * first initialised variable: Berry compares everything below it (the code)
 * to decide whether it can attach. */
LP_SHARED MeterConfig obis_configs[NUM_OBIS_CONFIGS] = {
    {{0x01, 0x00, 0x01, 0x08, 0x00, 0xff}, SML_WATT_HOUR, -1},
    {{0x01, 0x00, 0x02, 0x08, 0x00, 0xff}, SML_WATT_HOUR, -1},
    {{0x01, 0x00, 0x10, 0x07, 0x00, 0xff}, SML_WATT, 0},
};

/* History mode per table entry, written by Berry:
 * 0 = auto (from the unit: energy -> counter, W/V/A/Hz -> profile, else off),
 * 1 = off, 2 = counter, 3 = profile. Used when the ring is (re)started. */
enum
{
    HM_AUTO = 0,
    HM_OFF = 1,
    HM_COUNTER = 2,
    HM_PROFILE = 3
};
LP_SHARED uint8_t obis_hist_mode[12];

/* Raw value per entry: value = obis_raw[i] x 10^obis_scalers[i]. Integers,
 * because a float can't hold e.g. 523767.69 Wh with 0.01 Wh resolution. */
LP_SHARED int64_t obis_raw[NUM_OBIS_CONFIGS];
/* Bit i set: entry i was in the last good telegram */
LP_SHARED uint32_t obis_seen_mask = 0;
/* Scaler the meter sent for entry i in the last good telegram (12: whole words) */
LP_SHARED int8_t obis_scalers[12];

/* Learn mode: the last LEARN_N numeric entries seen in telegrams that are not
 * in the table (or are, with another unit). An entry's bit in learn_valid is
 * set once its telegram passed the CRC check. */
typedef struct
{
    unsigned char OBIS[6];
    uint8_t unit;
    int8_t scaler;
    uint32_t raw_lo; /* raw value, int64 split in two words */
    uint32_t raw_hi;
} LearnEntry;

#define LEARN_N 8
LP_SHARED LearnEntry learn[LEARN_N];
LP_SHARED uint32_t learn_valid = 0;

/* ---------------------------------------------------------------------------
 * History ring
 *
 * One record per interval, written by the LP core; Berry drains it and
 * advances read_seq (single producer, single consumer). Records are numbered
 * by a free-running seq; record seq lives in slot seq % slots. At most
 * slots - 1 records are kept, so the record before the oldest one is still
 * there: Berry uses it as the reference for the first counter delta.
 *
 * Record (rec_bytes, little endian, byte aligned):
 *   u8 seq (low 8 bits)   u8 flags (HF_*)
 *   u32 t: secIndex of the last telegram in the interval (HF_SEC), else the
 *          LP time (LP timer ticks >> 8) at the interval end
 *   per column, in column order:
 *     counter: i32 value at the interval end - col.base, in col.scaler
 *              (HIST_NO_I32: no value yet)
 *     profile: i16 mean, i16 min, i16 max in col.scaler (HIST_NO_I16: no data)
 * ------------------------------------------------------------------------- */
#define HIST_MAGIC 0x48495331u /* "HIS1": layout 1. New layout = new binary */
#define HIST_COLS 6
#ifndef HIST_DATA_BYTES
#define HIST_DATA_BYTES 1940
#endif
#define HIST_REC_HDR 6
#define HIST_NO_I32 ((int32_t)0x80000000)
#define HIST_NO_I16 ((int16_t)0x8000)

/* record flags */
#define HF_SEC 0x01    /* t is the meter's secIndex (else LP time) */
#define HF_NODATA 0x02 /* no good telegram in this interval */
#define HF_SAT 0x04    /* a value was saturated (clamped to the field) */
#define HF_SCALER 0x08 /* samples skipped: meter scaler can't be converted */
#define HF_FIRST 0x10  /* first interval after the ring (re)start: partial */

/* hist.flags */
#define HFL_RUNNING 0x01
#define HFL_BASE(c) (0x100u << (c)) /* counter column c has its base */

/* hist.cmd (Berry -> LP) */
#define HCMD_START 1 /* (re)start the ring with the current table and modes */
#define HCMD_STOP 2

typedef struct
{
    uint8_t obis[6];
    uint8_t mode;     /* HM_COUNTER or HM_PROFILE */
    int8_t scaler;    /* scaler of the stored values */
    uint32_t base_lo; /* counter: value at its first sample, int64 in col.scaler */
    uint32_t base_hi;
} HistCol;

typedef struct
{
    /* written by the LP core */
    uint32_t magic;       /* 0  HIST_MAGIC */
    uint32_t write_seq;   /* 1  seq of the next record */
    uint32_t drop_seq;    /* 2  records below it were dropped (overflow) */
    uint32_t overflows;   /* 3  records dropped since the ring start */
    uint32_t epoch;       /* 4  +1 per ring (re)start */
    uint32_t geom;        /* 5  slots | rec_bytes << 16 | ncols << 24 */
    uint32_t now_lt;      /* 6  LP time now (LP timer ticks >> 8) */
    uint32_t next_end_lt; /* 7  end of the running interval (LP time) */
    uint32_t flags;       /* 8  HFL_* */
    uint32_t wakes;       /* 9  wake requests sent to the HP core */
    /* written by Berry */
    uint32_t read_seq;     /* 10 next record Berry will read (LP: 0 at START) */
    uint32_t cmd;          /* 11 HCMD_*, cleared by the LP core */
    uint32_t interval_lt;  /* 12 interval length in LP time */
    uint32_t first_end_lt; /* 13 Berry: end of the current interval (UTC grid), applied once if ahead, then 0 */
    uint32_t wake_at;      /* 14 wake the HP at this many unread records (0: never) */
    uint32_t cal_utc;      /* 15 Berry's scratch: last LP time calibration (UTC s) */
    uint32_t cal_lt;       /* 16 ... and the LP time then */
    uint32_t interval_s;   /* 17 interval length in s (for Berry) */
    HistCol col[HIST_COLS]; /* 18..41 (4 words each), set by the LP core at START; data from 42 */
    uint8_t data[HIST_DATA_BYTES];
} Hist;

/* Not volatile (that costs a lot of code): the main loop has a compiler
 * barrier, so the Berry-written words are read again on every pass, and
 * write_seq is only stored after a barrier, once the record is complete. The
 * LP core has no cache and stores in order. */
LP_SHARED Hist hist;
#define BARRIER() __asm__ volatile("" ::: "memory")

/* Per column accumulators of the running interval (LP core only) */
static struct
{
    int32_t sum;
    int16_t mn, mx;
    uint16_t n;
} acc[HIST_COLS];
static uint8_t col_idx[HIST_COLS]; /* table entry of each column */
static uint8_t ival_flags;
static uint8_t ival_tel; /* a good telegram was in this interval */
static uint32_t ival_sec;

/* Values of the telegram being received; only copied to obis_raw[] once the
 * telegram's CRC has been checked (SML_FINAL). */
static int64_t pending_raw[NUM_OBIS_CONFIGS];
static int8_t pending_scalers[NUM_OBIS_CONFIGS];
static uint32_t pending_mask = 0;
static uint32_t learn_pending = 0;
static uint8_t learn_next = 0;

/* 6-byte OBIS compare/copy as plain loops: newlib's memcmp/memcpy would
 * take ~300 B of LP RAM */
static bool obis_eq(const unsigned char *a, const unsigned char *b)
{
    for (uint8_t k = 0; k < 6; k++)
    {
        if (a[k] != b[k])
        {
            return false;
        }
    }
    return true;
}

static void obis_cpy(unsigned char *d, const unsigned char *s)
{
    for (uint8_t k = 0; k < 6; k++)
    {
        d[k] = s[k];
    }
}

static void learn_record(const unsigned char *obis, uint8_t unit, int8_t scaler, int64_t raw)
{
    uint8_t k;
    for (k = 0; k < LEARN_N; k++)
    {
        if (learn[k].unit != 0 && obis_eq(learn[k].OBIS, obis))
        {
            break; /* known code: update in place */
        }
    }
    if (k == LEARN_N)
    {
        k = learn_next; /* new code: replace the oldest slot */
        learn_next = (learn_next + 1) % LEARN_N;
        learn_valid &= ~(1u << k);
        learn[k].unit = 0; /* mark empty while the OBIS changes */
        obis_cpy(learn[k].OBIS, obis);
    }
    learn[k].scaler = scaler;
    learn[k].raw_lo = (uint32_t)((uint64_t)raw & 0xffffffffu);
    learn[k].raw_hi = (uint32_t)((uint64_t)raw >> 32);
    learn[k].unit = unit;
    learn_pending |= (1u << k);
}

static void handle_list_end(void)
{
    unsigned char obis[6];
    uint8_t unit = 0;
    signed char scaler = 0;
    int64_t raw = 0;
    if (!smlOBISRaw(obis, &unit, &scaler, &raw) || unit == 0)
    {
        return; /* not a numeric reading (or already handled) */
    }
    for (uint8_t i = 0; i < NUM_OBIS_CONFIGS; i++)
    {
        uint8_t cfg_unit = obis_configs[i].unit;
        if (cfg_unit == 0)
        {
            break; /* end of the configured entries */
        }
        if (!obis_eq(obis_configs[i].OBIS, obis))
        {
            continue;
        }
        if (cfg_unit != unit)
        {
            break; /* unit mismatch: don't store a bogus reading, learn it */
        }
        pending_raw[i] = raw;
        pending_scalers[i] = scaler;
        pending_mask |= (1u << i);
        return;
    }
    learn_record(obis, unit, scaler, raw);
}

/* ---------------------------------------------------------------------------
 * History helpers. No 64-bit division and no float: libgcc's would cost
 * about 2 KB of the 8 KB LP RAM.
 * ------------------------------------------------------------------------- */

/* Profile sample: raw x 10^from as int16 x 10^to, rounded half away from
 * zero, clamped to +-32767 (HF_SAT). HF_SCALER and HIST_NO_I16 if the scalers
 * are more than 4 decades apart. */
static int16_t profile_value(int64_t raw, int8_t from, int8_t to)
{
    int d = from - to;
    if (d > 4 || d < -4)
    {
        ival_flags |= HF_SCALER;
        return HIST_NO_I16;
    }
    /* clamp to int32 first; anything that big saturates anyway */
    int32_t v = raw > 0x7fff0000LL ? 0x7fff0000 : raw < -0x7fff0000LL ? -0x7fff0000 : (int32_t)raw;
    for (; d > 0; d--)
    {
        if (v < 100000000 && v > -100000000)
        {
            v *= 10;
        }
    }
    if (d < 0)
    {
        int32_t m = 1;
        while (d++)
        {
            m *= 10;
        }
        v = (v + (v < 0 ? -(m / 2) : m / 2)) / m;
    }
    if (v > 32767 || v < -32767)
    {
        ival_flags |= HF_SAT;
        return v < 0 ? -32767 : 32767;
    }
    return (int16_t)v;
}

static uint8_t mode_of(uint8_t i)
{
    uint8_t m = obis_hist_mode[i];
    if (m != HM_AUTO)
    {
        return m;
    }
    switch (obis_configs[i].unit)
    {
    case SML_WATT_HOUR:
    case SML_VAR_HOUR:
    case SML_VOLT_AMPERE_HOUR:
        return HM_COUNTER;
    case SML_WATT:
    case SML_VAR:
    case SML_VOLT_AMPERE:
    case SML_VOLT:
    case SML_AMPERE:
    case SML_HERTZ:
        return HM_PROFILE;
    default:
        return HM_OFF;
    }
}

static void put16(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)v;
    p[1] = (uint8_t)(v >> 8);
}

static void put32(uint8_t *p, uint32_t v)
{
    put16(p, v);
    put16(p + 2, v >> 16);
}

static void ival_reset(uint8_t flags)
{
    for (uint8_t c = 0; c < HIST_COLS; c++)
    {
        acc[c].sum = 0;
        acc[c].n = 0;
    }
    ival_flags = flags;
    ival_tel = 0;
}

static void hist_start(uint32_t now)
{
    uint8_t nc = 0, rb = HIST_REC_HDR;
    for (uint8_t i = 0; i < NUM_OBIS_CONFIGS && obis_configs[i].unit != 0; i++)
    {
        uint8_t m = mode_of(i);
        if ((m != HM_COUNTER && m != HM_PROFILE) || nc == HIST_COLS)
        {
            continue;
        }
        HistCol *col = &hist.col[nc];
        obis_cpy(col->obis, obis_configs[i].OBIS);
        col->mode = m;
        col->scaler = obis_configs[i].scaler; /* counters: replaced by the meter's */
        col->base_lo = 0;
        col->base_hi = 0;
        col_idx[nc++] = i;
        rb += (m == HM_COUNTER) ? 4 : 6;
    }
    uint32_t slots = HIST_DATA_BYTES / rb;
    hist.geom = slots | ((uint32_t)rb << 16) | ((uint32_t)nc << 24);
    hist.write_seq = 0;
    hist.drop_seq = 0;
    hist.read_seq = 0;
    hist.overflows = 0;
    hist.epoch++;
    hist.flags &= ~(HFL_RUNNING | 0xff00u);
    ival_reset(HF_FIRST);
    if (hist.interval_lt != 0 && nc != 0)
    {
        hist.next_end_lt = now + hist.interval_lt; /* see first_end_lt in hist_poll */
        hist.flags |= HFL_RUNNING;
    }
}

/* After a good telegram (values committed): feed the running interval */
static void hist_sample(bool has_sec, uint32_t sec)
{
    if (!(hist.flags & HFL_RUNNING))
    {
        return;
    }
    ival_tel = 1;
    if (has_sec)
    {
        ival_sec = sec;
        ival_flags |= HF_SEC;
    }
    uint8_t nc = (uint8_t)(hist.geom >> 24);
    for (uint8_t c = 0; c < nc; c++)
    {
        uint8_t i = col_idx[c];
        if (!(obis_seen_mask & (1u << i)))
        {
            continue;
        }
        HistCol *col = &hist.col[c];
        if (col->mode == HM_COUNTER)
        {
            if (!(hist.flags & HFL_BASE(c)))
            {
                /* first value: keep the meter's resolution */
                int64_t v = obis_raw[i];
                col->scaler = obis_scalers[i];
                col->base_lo = (uint32_t)v;
                col->base_hi = (uint32_t)((uint64_t)v >> 32);
                hist.flags |= HFL_BASE(c);
            }
            continue;
        }
        int16_t x = profile_value(obis_raw[i], obis_scalers[i], col->scaler);
        if (x == HIST_NO_I16)
        {
            continue;
        }
        if (acc[c].n == 0 || x < acc[c].mn)
        {
            acc[c].mn = x;
        }
        if (acc[c].n == 0 || x > acc[c].mx)
        {
            acc[c].mx = x;
        }
        if (acc[c].n < 65535)
        {
            acc[c].sum += x;
            acc[c].n++;
        }
    }
}

/* oldest record still in the ring */
static uint32_t hist_oldest(void)
{
    uint32_t oldest = hist.read_seq;
    if ((int32_t)(hist.drop_seq - oldest) > 0)
    {
        oldest = hist.drop_seq;
    }
    return oldest;
}

/* Interval end: append one record */
static void hist_close(uint32_t now)
{
    uint32_t slots = hist.geom & 0xffffu;
    uint32_t rb = (hist.geom >> 16) & 0xffu;
    uint8_t nc = (uint8_t)(hist.geom >> 24);
    uint32_t w = hist.write_seq;
    if (slots < 2)
    {
        return;
    }
    if (w - hist_oldest() >= slots - 1)
    {
        /* full: drop the oldest record (Berry didn't drain in time) */
        hist.drop_seq = w - (slots - 1) + 1;
        hist.overflows++;
    }
    uint8_t *rec = &hist.data[(w % slots) * rb];
    uint8_t *p = rec + HIST_REC_HDR;
    for (uint8_t c = 0; c < nc; c++)
    {
        HistCol *col = &hist.col[c];
        if (col->mode == HM_COUNTER)
        {
            int32_t d = HIST_NO_I32;
            uint8_t i = col_idx[c];
            if (obis_scalers[i] != col->scaler)
            {
                /* the meter changed its scaler: the base no longer fits */
                ival_flags |= HF_SCALER;
            }
            else if (hist.flags & HFL_BASE(c))
            {
                int64_t base = (int64_t)(((uint64_t)col->base_hi << 32) | col->base_lo);
                int64_t v = obis_raw[i] - base;
                d = (int32_t)v;
                if ((int64_t)d != v || d == HIST_NO_I32)
                {
                    d = v < 0 ? -0x7fffffff : 0x7fffffff;
                    ival_flags |= HF_SAT;
                }
            }
            put32(p, (uint32_t)d);
            p += 4;
        }
        else
        {
            int16_t mean = HIST_NO_I16, mn = HIST_NO_I16, mx = HIST_NO_I16;
            if (acc[c].n)
            {
                mean = (int16_t)(acc[c].sum / (int32_t)acc[c].n);
                mn = acc[c].mn;
                mx = acc[c].mx;
            }
            put16(p, (uint16_t)mean);
            put16(p + 2, (uint16_t)mn);
            put16(p + 4, (uint16_t)mx);
            p += 6;
        }
    }
    uint8_t fl = ival_flags;
    if (ival_tel == 0)
    {
        fl = (fl | HF_NODATA) & ~HF_SEC;
    }
    rec[0] = (uint8_t)w;
    rec[1] = fl;
    put32(rec + 2, (fl & HF_SEC) ? ival_sec : now);
    BARRIER();
    hist.write_seq = w + 1; /* publish the record */
    ival_reset(0);

    /* wake the HP core when the ring fills up; repeated for every record
     * while above the mark, in case a wake was missed */
    if (hist.wake_at != 0 && w + 1 - hist_oldest() >= hist.wake_at)
    {
        hist.wakes++;
        ulp_lp_core_wakeup_main_processor();
    }
}

static void hist_poll(uint32_t now)
{
    hist.now_lt = now;
    uint32_t cmd = hist.cmd;
    if (cmd != 0)
    {
        if (cmd == HCMD_START)
        {
            hist_start(now);
        }
        else
        {
            hist.flags &= ~HFL_RUNNING;
        }
        hist.cmd = 0;
    }
    /* Berry moves the current interval's end onto the UTC grid (at START and
     * as its NTP calibration of the LP clock improves) */
    uint32_t fe = hist.first_end_lt;
    if (fe != 0)
    {
        if ((fe - now - 1u) < hist.interval_lt * 2u)
        {
            hist.next_end_lt = fe;
        }
        hist.first_end_lt = 0;
    }
    if ((hist.flags & HFL_RUNNING) && (int32_t)(now - hist.next_end_lt) >= 0)
    {
        hist_close(now);
        uint32_t iv = hist.interval_lt;
        if (iv == 0)
        {
            hist.flags &= ~HFL_RUNNING;
            return;
        }
        hist.next_end_lt += iv;
        if ((int32_t)(now - hist.next_end_lt) >= 0)
        {
            hist.next_end_lt = now + iv; /* fell behind (interval changed): resync */
        }
    }
}

static uint32_t lp_time(void)
{
    return (uint32_t)(ulp_lp_core_lp_timer_get_cycle_count() >> 8);
}

static void commit_pending(void)
{
    for (uint8_t i = 0; i < NUM_OBIS_CONFIGS; i++)
    {
        if (pending_mask & (1u << i))
        {
            obis_raw[i] = pending_raw[i];
            obis_scalers[i] = pending_scalers[i];
        }
    }
    obis_seen_mask = pending_mask;
    pending_mask = 0;
    learn_valid |= learn_pending;
    learn_pending = 0;
    uint32_t sec = 0;
    bool has_sec = smlSecIndex(&sec);
    if (has_sec)
    {
        sml_sec_index = sec;
        sml_sec_lt = lp_time();
        sml_sec_flags = 3;
    }
    else
    {
        sml_sec_flags &= ~1u;
    }
    hist_sample(has_sec, sec);
    sml_frame_count++;
}

static void process_byte(uint8_t b)
{
    switch (smlState(b))
    {
    case SML_LISTEND:
        handle_list_end();
        break;
    case SML_UNEXPECTED:
        sml_unexpected_count++;
        sml_unexpected_total++;
        pending_mask = 0;
        learn_pending = 0;
        break;
    case SML_CHECKSUM_ERROR:
        sml_crc_error_count++;
        pending_mask = 0;
        learn_pending = 0;
        break;
    case SML_FINAL:
        sml_unexpected_count = 0;
        commit_pending();
        break;
    default:
        break;
    }
}

#ifndef LP_SML_HOST_TEST
static void uart_inv_poll(void)
{
    uint32_t want = lp_uart_invert & 1u;
    if (LP_UART.conf0_sync.rxd_inv != want)
    {
        /* What uart_ll_inverse_signal() does for RXD only: that helper also
         * rewrites the other 9 inversion bits and costs ~180 B more LP RAM */
        LP_UART.conf0_sync.rxd_inv = want;
        uart_ll_update(&LP_UART);
    }
    lp_uart_inv_state = 0x100u | LP_UART.conf0_sync.rxd_inv;
}

int main(void)
{
    extern uint32_t end; /* linker: end of .bss */
    uint32_t *p = &end;
    uint32_t *sp = (uint32_t *)__builtin_frame_address(0) - 32; /* keep clear of this frame */

    (void)lp_sml_version;
    (void)lp_load_stamp;
    lp_stack_floor = (uint32_t)&end;
    while (p < sp)
    {
        *p++ = LP_STACK_PAINT;
    }
    hist.magic = HIST_MAGIC; /* main() runs once per ULP.load */
    while (1)
    {
        BARRIER();
        lp_heartbeat++;
        hist_poll(lp_time());
        uart_inv_poll();
        /* Read the LP UART RX FIFO (16 bytes, ~16 ms at 9600 Bd) directly:
         * lp_core_uart_read_bytes() and its HAL take ~700 B of LP RAM. The
         * HP side configured the UART (ULP.uart_init). An overflow only costs
         * bytes, i.e. one telegram with a bad CRC. */
        uint32_t n = uart_ll_get_rxfifo_len(&LP_UART);
        while (n--)
        {
            process_byte((uint8_t)LP_UART.fifo.val);
        }
    }

    return 0;
}
#endif
