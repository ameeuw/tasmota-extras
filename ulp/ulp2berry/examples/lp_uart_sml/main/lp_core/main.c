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
#ifndef LP_SML_HOST_TEST
#include "hal/uart_ll.h"
#endif
#include "sml.h"

/* Layout/protocol version of the Berry <-> LP interface ("SML" + 3).
 * Berry checks it (plus the code itself) before attaching to a running core.
 * 3: raw int64 values, secIndex. */
#define LP_SML_VERSION 0x534D4C03u
volatile const uint32_t lp_sml_version = LP_SML_VERSION;

/* +1 per pass of the main loop: Berry reads it twice to see the core runs */
uint32_t lp_heartbeat = 0;
/* Written by Berry right after ULP.load/run (UTC seconds, 0 = unknown);
 * the LP core never touches it. Tells how long this binary has been running. */
volatile uint32_t lp_load_stamp = 0;

uint32_t sml_unexpected_count = 0;   /* bad bytes since the last good telegram */
uint32_t sml_unexpected_total = 0;   /* bad bytes since load */
uint32_t sml_crc_error_count = 0;    /* telegrams rejected for a bad CRC */
/* Incremented after every telegram whose CRC was OK and whose values were
 * committed to obis_raw[]. Berry can use it to tell fresh from stale data. */
uint32_t sml_frame_count = 0;

/* Meter time: secIndex (SML_Time CHOICE 1: seconds counter of the meter,
 * +1 per telegram on the AS2020) of the last good telegram that had one */
uint32_t sml_sec_index = 0;
/* bit 0: the last good telegram had a secIndex, bit 1: one was seen since load */
uint32_t sml_sec_flags = 0;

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
MeterConfig obis_configs[NUM_OBIS_CONFIGS] = {
    {{0x01, 0x00, 0x01, 0x08, 0x00, 0xff}, SML_WATT_HOUR, -1},
    {{0x01, 0x00, 0x02, 0x08, 0x00, 0xff}, SML_WATT_HOUR, -1},
    {{0x01, 0x00, 0x10, 0x07, 0x00, 0xff}, SML_WATT, 0},
};

/* Raw value per entry: value = obis_raw[i] x 10^obis_scalers[i]. Integers,
 * because a float can't hold e.g. 523767.69 Wh with 0.01 Wh resolution. */
int64_t obis_raw[NUM_OBIS_CONFIGS];
/* Bit i set: entry i was in the last good telegram */
uint32_t obis_seen_mask = 0;
/* Scaler the meter sent for entry i in the last good telegram (12: whole words) */
int8_t obis_scalers[12];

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
LearnEntry learn[LEARN_N];
uint32_t learn_valid = 0;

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
        sml_sec_flags = 3;
    }
    else
    {
        sml_sec_flags &= ~1u;
    }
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
int main(void)
{
    (void)lp_sml_version;
    (void)lp_load_stamp;
    while (1)
    {
        lp_heartbeat++;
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
