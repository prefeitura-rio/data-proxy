#include "options.h"
#include <stdarg.h>
#include <stddef.h>
#include <setjmp.h>
#include <cmocka.h>

/** Accept finite, nonnegative estimates in supported numeric forms. */
static void parses_public_row_estimates(void **state) {
  const struct {
    const char *name;
    const char *input;
    double expected;
  } cases[] = {{"zero estimate", "0", 0},
               {"whole rows", "1000", 1000},
               {"fractional estimate", "2.5", 2.5},
               {"scientific notation", "1e6", 1000000}};
  (void)state;

  for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
    double value = -1;
    print_message("case: %s\n", cases[i].name);
    assert_true(pg_data_proxy_parse_rows(cases[i].input, &value));
    assert_true(value == cases[i].expected);
  }
}

/** Reject invalid estimates without modifying the caller's output. */
static void rejects_invalid_estimates_without_changing_output(void **state) {
  const struct {
    const char *name;
    const char *input;
  } cases[] = {{"missing value", NULL},
               {"empty value", ""},
               {"negative value", "-1"},
               {"not a number", "NaN"},
               {"positive infinity", "Infinity"},
               {"negative infinity", "-Infinity"},
               {"overflow", "1e9999"},
               {"underflow", "1e-9999"},
               {"trailing characters", "12rows"},
               {"leading whitespace", " 12"},
               {"trailing whitespace", "12 "},
               {"non-number", "rows"}};
  (void)state;

  for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
    double value = 42;
    print_message("case: %s\n", cases[i].name);
    assert_false(pg_data_proxy_parse_rows(cases[i].input, &value));
    assert_true(value == 42);
  }
}

int pg_data_proxy_wire_tests(void);

/** Run the standalone row-estimate parsing and wire protocol tests. */
int main(void) {
  const struct CMUnitTest tests[] = {
      cmocka_unit_test(parses_public_row_estimates),
      cmocka_unit_test(rejects_invalid_estimates_without_changing_output)};
  return cmocka_run_group_tests(tests, NULL, NULL) + pg_data_proxy_wire_tests();
}
