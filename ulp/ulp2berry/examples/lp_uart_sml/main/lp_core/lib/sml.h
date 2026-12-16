#ifndef SML_H
#define SML_H

#ifdef __cplusplus
extern "C"
{
#endif

  /*!
   * \file Parse and interpret an SML (Smart Message Language) message.
   *
   * The library uses shared static memory to store the parsed SML message.
   * Use \ref smlState to parse the message byte by byte.
   * This will store the parsed data in static memory.
   * To access values, check whether the OBIS code you are interested in has just
   * been parsed via \ref smlOBISCheck and if so, parse that value using \ref
   * smlOBISByUnit to get the data in full precision or one of the convenience
   * functions like \ref smlOBISW to get the data directly as double in the
   * specified unit.
   */

#include <stdbool.h>
#include <stdint.h>

  typedef enum
  {
    SML_START,
    SML_END,
    SML_VERSION,
    SML_NEXT,
    SML_LISTSTART,
    SML_LISTEND,
    SML_LISTEXTENDED,
    SML_DATA,
    SML_HDATA,
    SML_DATAEND,
    SML_BLOCKSTART,
    SML_BLOCKEND,
    SML_CHECKSUM,
    SML_CHECKSUM_ERROR, /* calculated checksum does not match */
    SML_UNEXPECTED,     /* unexpected byte received */
    SML_FINAL,          /* final state, checksum OK */
    SML_DATA_SIGNED_INT,
    SML_DATA_UNSIGNED_INT,
    SML_DATA_OCTET_STRING,
  } sml_states_t;

  typedef enum
  {
    SML_YEAR = 1,
    SML_MONTH = 2,
    SML_WEEK = 3,
    SML_DAY = 4,
    SML_HOUR = 5,
    SML_MIN = 6,
    SML_SECOND = 7,
    SML_DEGREE = 8,
    SML_DEGREE_CELSIUS = 9,
    SML_CURRENCY = 10,
    SML_METRE = 11,
    SML_METRE_PER_SECOND = 12,
    SML_CUBIC_METRE = 13,
    SML_CUBIC_METRE_CORRECTED = 14,
    SML_CUBIC_METRE_PER_HOUR = 15,
    SML_CUBIC_METRE_PER_HOUR_CORRECTED = 16,
    SML_CUBIC_METRE_PER_DAY = 17,
    SML_CUBIC_METRE_PER_DAY_CORRECTED = 18,
    SML_LITRE = 19,
    SML_KILOGRAM = 20,
    SML_NEWTON = 21,
    SML_NEWTONMETER = 22,
    SML_PASCAL = 23,
    SML_BAR = 24,
    SML_JOULE = 25,
    SML_JOULE_PER_HOUR = 26,
    SML_WATT = 27,
    SML_VOLT_AMPERE = 28,
    SML_VAR = 29,
    SML_WATT_HOUR = 30,
    SML_VOLT_AMPERE_HOUR = 31,
    SML_VAR_HOUR = 32,
    SML_AMPERE = 33,
    SML_COULOMB = 34,
    SML_VOLT = 35,
    SML_VOLT_PER_METRE = 36,
    SML_FARAD = 37,
    SML_OHM = 38,
    SML_OHM_METRE = 39,
    SML_WEBER = 40,
    SML_TESLA = 41,
    SML_AMPERE_PER_METRE = 42,
    SML_HENRY = 43,
    SML_HERTZ = 44,
    SML_ACTIVE_ENERGY_METER_CONSTANT_OR_PULSE_VALUE = 45,
    SML_REACTIVE_ENERGY_METER_CONSTANT_OR_PULSE_VALUE = 46,
    SML_APPARENT_ENERGY_METER_CONSTANT_OR_PULSE_VALUE = 47,
    SML_VOLT_SQUARED_HOURS = 48,
    SML_AMPERE_SQUARED_HOURS = 49,
    SML_KILOGRAM_PER_SECOND = 50,
    SML_KELVIN = 52,
    SML_VOLT_SQUARED_HOUR_METER_CONSTANT_OR_PULSE_VALUE = 53,
    SML_AMPERE_SQUARED_HOUR_METER_CONSTANT_OR_PULSE_VALUE = 54,
    SML_METER_CONSTANT_OR_PULSE_VALUE = 55,
    SML_PERCENTAGE = 56,
    SML_AMPERE_HOUR = 57,
    SML_ENERGY_PER_VOLUME = 60,
    SML_CALORIFIC_VALUE = 61,
    SML_MOLE_PERCENT = 62,
    SML_MASS_DENSITY = 63,
    SML_PASCAL_SECOND = 64,
    SML_RESERVED = 253,
    SML_OTHER_UNIT = 254,
    SML_COUNT = 255
  } sml_units_t;

  /*! Parse a single byte of an SML message and return the status after parsing
   * that. */
  sml_states_t smlState(unsigned char byte);

  /* ! Return whether the 6-character OBIS identifier (binary encoded) matches to
   * the last received message.
   * If it does, use one of the specific functions to retrieve the value.
   *
   * Calling this function makes sense after a list was received and parsed, i.e.
   * after the state was \ref SML_LISTEND .
   *
   * OBIS (Object Identification System) identifies the kind of message that was
   * received in the format `A-B:C.D.E*F`, the encoding in \p obis is
   * an array `{A, B, C, D, E, F}`.
   * For example `{0x01, 0x00, 0x01, 0x08, 0x01, 0xff}` encodes `1-0:1.8.1*255`,
   which is the electric meter reading.
   * If the message matches this particular OBIS identifier, we know that a meter
   reading in Wh (Watt hours) was received and we can then read it using \ref
   smlOBISWh.
   */
  bool smlOBISCheck(unsigned char *obis);

  /*! Copy the first \p maxSize bytes of the name/identifier of the manufacturer
   * into buffer \p str. Use this after reading OBIS code `{0x81, 0x81, 0xc7,
   * 0x82, 0x03, 0xff}` i.e. 129-129:199.130.3*255.
   */
  void smlOBISManufacturer(unsigned char *str, int maxSize);

  /*! Copy the value last read into \p val and the read scaler into \p scaler and
   * ensure that it has unit \p unit . If the unit was assumed wrongly, set \p val
   * to -1.
   * The final value is `val x 10^scaler`.
   *
   * There are 'convenience' functions that wrap this function to return the
   * actual value as double, see below.
   *
   * \return nothing, but set \p val to -1 in case of an error.
   */
  int64_t smlOBISByUnit(signed char *scaler, sml_units_t unit);
  float smlPow(int64_t val, signed char scaler);
  /*! Copy OBIS code, unit, scaler and raw value of the last list entry,
   * whatever its unit. Returns false if it isn't a numeric reading, and for
   * an entry it already returned (each entry is reported once, even when the
   * enclosing list's trailing elements fire SML_LISTEND again). */
  bool smlOBISRaw(unsigned char *obis, unsigned char *unit, signed char *scaler,
                  int64_t *val);
  void smlOBISUnit(float *val, sml_units_t unit);
  /*! secIndex (seconds counter of the meter, SML_Time CHOICE 1) of the
   * current telegram, from actSensorTime, refTime or a valTime. Returns false
   * if the telegram has none (so far). Reset at the start of each telegram;
   * read it at SML_FINAL. */
  bool smlSecIndex(uint32_t *sec);

  // Be aware that double on Arduino UNO is just 32 bit

  /*! Convenience function to get a reading in Watt hours.*/
  void smlOBISWh(float *wh);
  /*! Convenience function to get a reading in Watts.*/
  void smlOBISW(float *w);
  /*! Convenience function to get a reading in Volts.*/
  void smlOBISVolt(float *v);
  /*! Convenience function to get a reading in Amperes.*/
  void smlOBISAmpere(float *a);
  /*! Convenience function to get a reading in Hertz.*/
  void smlOBISHertz(float *h);
  /*! Convenience function to get a reading in Degrees.*/
  void smlOBISDegree(float *d);

#ifdef __cplusplus
}
#endif

#endif
