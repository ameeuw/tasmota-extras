/*
 * SPDX-FileCopyrightText: 2023 Espressif Systems (Shanghai) CO LTD
 *
 * SPDX-License-Identifier: Apache-2.0
 */

#include <string.h>
#include "ulp_lp_core_print.h"
#include "ulp_lp_core_utils.h"
#include "ulp_lp_core_uart.h"
#include "sml.h"

/* Layout/protocol version of the Berry <-> LP interface ("SML" + 2).
 * Berry checks it (plus the code itself) before attaching to a running core. */
#define LP_SML_VERSION 0x534D4C02u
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
 * committed to obis_values[]. Berry can use it to tell fresh from stale data. */
uint32_t sml_frame_count = 0;

typedef struct
{
    unsigned char OBIS[6];
    uint8_t unit;
    int8_t scaler;
} MeterConfig;

#define NUM_OBIS_CONFIGS 10

/* The table is scanned up to the first entry with unit == 0 (or the end). */
MeterConfig obis_configs[NUM_OBIS_CONFIGS] = {
    {{0x01, 0x00, 0x01, 0x08, 0x01, 0xff}, SML_WATT_HOUR, 1},
    {{0x01, 0x00, 0x01, 0x08, 0x00, 0xff}, SML_WATT_HOUR, 1},
};

float obis_values[NUM_OBIS_CONFIGS];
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

/* Values of the telegram being received; only copied to obis_values[] once the
 * telegram's CRC has been checked (SML_FINAL). */
static float pending_values[NUM_OBIS_CONFIGS];
static int8_t pending_scalers[NUM_OBIS_CONFIGS];
static uint32_t pending_mask = 0;
static uint32_t learn_pending = 0;
static uint8_t learn_next = 0;

#define LP_UART_PORT_NUM LP_UART_NUM_0

static void learn_record(const unsigned char *obis, uint8_t unit, int8_t scaler, int64_t raw)
{
    uint8_t k;
    for (k = 0; k < LEARN_N; k++)
    {
        if (learn[k].unit != 0 && memcmp(learn[k].OBIS, obis, 6) == 0)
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
        memcpy(learn[k].OBIS, obis, 6);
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
        return; /* not a numeric reading */
    }
    for (uint8_t i = 0; i < NUM_OBIS_CONFIGS; i++)
    {
        uint8_t cfg_unit = obis_configs[i].unit;
        if (cfg_unit == 0)
        {
            break; /* end of the configured entries */
        }
        if (memcmp(obis_configs[i].OBIS, obis, 6) != 0)
        {
            continue;
        }
        if (cfg_unit != unit)
        {
            break; /* unit mismatch: don't store a bogus reading, learn it */
        }
        pending_values[i] = smlPow(raw, scaler);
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
            obis_values[i] = pending_values[i];
            obis_scalers[i] = pending_scalers[i];
        }
    }
    obis_seen_mask = pending_mask;
    pending_mask = 0;
    learn_valid |= learn_pending;
    learn_pending = 0;
    sml_frame_count++;
}

int main(void)
{
    sml_states_t sml_state;
    /* the LP UART FIFO holds 16 bytes; 64 keeps main's frame (and the stack) small */
    uint8_t data[64] = {0};
    int length = 0;

    (void)lp_sml_version;
    (void)lp_load_stamp;
    /* Read data from the LP_UART */
    while (1)
    {
        lp_heartbeat++;
        length = lp_core_uart_read_bytes(LP_UART_PORT_NUM, data, (sizeof(data) - 1), 10);
        if (length > 0)
        {
            for (uint16_t i = 0; i < length; i++)
            {
                sml_state = smlState(data[i]);
                switch (sml_state)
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
        }
    }

    return 0;
}
