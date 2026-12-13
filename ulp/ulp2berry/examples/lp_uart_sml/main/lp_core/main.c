/*
 * SPDX-FileCopyrightText: 2023 Espressif Systems (Shanghai) CO LTD
 *
 * SPDX-License-Identifier: Apache-2.0
 */

#include "ulp_lp_core_print.h"
#include "ulp_lp_core_utils.h"
#include "ulp_lp_core_uart.h"
#include "sml.h"

uint32_t sml_unexpected_count = 0;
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

/* Values of the telegram being received; only copied to obis_values[] once the
 * telegram's CRC has been checked (SML_FINAL). */
static float pending_values[NUM_OBIS_CONFIGS];
static uint32_t pending_mask = 0;

#define LP_UART_PORT_NUM LP_UART_NUM_0

static void handle_list_end(void)
{
    for (uint8_t i = 0; i < NUM_OBIS_CONFIGS; i++)
    {
        uint8_t unit = obis_configs[i].unit;
        if (unit == 0)
        {
            break; /* end of the configured entries */
        }
        if (!smlOBISCheck(obis_configs[i].OBIS))
        {
            continue;
        }
        signed char scaler = 0;
        int64_t raw = smlOBISByUnit(&scaler, (sml_units_t)unit);
        if (raw == -1)
        {
            /* unit mismatch (or no value): don't store a bogus reading */
            return;
        }
        pending_values[i] = smlPow(raw, scaler);
        pending_mask |= (1u << i);
        return;
    }
}

static void commit_pending(void)
{
    for (uint8_t i = 0; i < NUM_OBIS_CONFIGS; i++)
    {
        if (pending_mask & (1u << i))
        {
            obis_values[i] = pending_values[i];
        }
    }
    pending_mask = 0;
    sml_frame_count++;
}

int main(void)
{
    sml_states_t sml_state;
    uint8_t data[256] = {0};
    int length = 0;

    (void)obis_configs[0].unit;
    (void)obis_values[0];
    /* Read data from the LP_UART */
    while (1)
    {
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
                    pending_mask = 0;
                    break;
                case SML_CHECKSUM_ERROR:
                    pending_mask = 0;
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
