#include "wire.h"
#include <stdarg.h>
#include <stddef.h>
#include <setjmp.h>
#include <string.h>
#include <cmocka.h>

/** Encode exact values and escaped catalog names without floating-point loss.
 */
static void encodes_exact_request(void **state) {
  const ProxyAtom elements[] = {
      {.integer = INT64_MIN}, {.is_null = true}, {.integer = INT64_MAX}};
  const ProxyPredicate predicates[] = {{.column = "id",
                                        .type = PROXY_INT8,
                                        .operation = PROXY_EQ_ANY,
                                        .elements = elements,
                                        .count = 3},
                                       {.column = "flag",
                                        .type = PROXY_BOOL,
                                        .operation = PROXY_EQ,
                                        .value.boolean = false}};
  const ProxyOrder ordering[] = {
      {.column = "odd\"\\\nname", .type = PROXY_INT8, .descending = true}};
  const char *expected =
      "{\"operation\":\"scan\",\"predicates\":[{\"column\":\"id\",\"operator\":"
      "\"eq_any\",\"type\":\"bigint\",\"value\":[\"-9223372036854775808\",null,"
      "\"9223372036854775807\"]},{\"column\":\"flag\",\"operator\":\"eq\","
      "\"type\":\"boolean\",\"value\":false}],\"order_by\":[{\"column\":"
      "\"odd\\\"\\\\\\nname\",\"type\":\"bigint\",\"direction\":\"desc\","
      "\"nulls\":\"last\"}]}";
  char output[1024];
  size_t required;
  (void)state;

  required = pg_data_proxy_request_json(predicates, 2, ordering, 1, NULL, 0);
  assert_int_equal(required, strlen(expected) + 1);
  assert_int_equal(pg_data_proxy_request_json(predicates, 2, ordering, 1,
                                              output, sizeof(output)),
                   required);
  assert_string_equal(output, expected);
}

/** Keep empty arrays, NULL arrays and scalar NULLs distinct in the protocol. */
static void preserves_null_and_empty_arrays(void **state) {
  const ProxyPredicate predicates[] = {
      {.column = "id", .type = PROXY_INT8, .operation = PROXY_EQ_ANY},
      {.column = "id",
       .type = PROXY_INT8,
       .operation = PROXY_NEQ_ALL,
       .array_is_null = true},
      {.column = "flag",
       .type = PROXY_BOOL,
       .operation = PROXY_EQ,
       .value.is_null = true},
      {.column = "flag", .type = PROXY_BOOL, .operation = PROXY_IS_NULL}};
  char output[1024];
  (void)state;

  assert_true(pg_data_proxy_request_json(predicates, 4, NULL, 0, output,
                                         sizeof(output)) > 0);
  assert_non_null(strstr(output, "\"value\":[]"));
  assert_non_null(strstr(
      output, "\"operator\":\"neq_all\",\"type\":\"bigint\",\"value\":null"));
  assert_non_null(strstr(
      output, "\"operator\":\"eq\",\"type\":\"boolean\",\"value\":null"));
  assert_non_null(
      strstr(output, "\"operator\":\"is_null\",\"type\":\"boolean\"}"));
}

/** Reject malformed states and undersized buffers without modifying output. */
static void rejects_invalid_requests(void **state) {
  ProxyPredicate predicate = {
      .column = "flag", .type = PROXY_BOOL, .operation = PROXY_GT};
  char output[64] = "unchanged";
  size_t required;
  (void)state;

  assert_int_equal(pg_data_proxy_request_json(&predicate, 1, NULL, 0, output,
                                              sizeof(output)),
                   0);
  assert_string_equal(output, "unchanged");
  assert_int_equal(
      pg_data_proxy_request_json(NULL, 1, NULL, 0, output, sizeof(output)), 0);
  assert_int_equal(
      pg_data_proxy_request_json(NULL, 0, NULL, 1, output, sizeof(output)), 0);
  predicate.type = PROXY_INT8;
  predicate.operation = PROXY_EQ_ANY;
  predicate.count = 1;
  assert_int_equal(pg_data_proxy_request_json(&predicate, 1, NULL, 0, output,
                                              sizeof(output)),
                   0);
  required = pg_data_proxy_request_json(NULL, 0, NULL, 0, NULL, 0);
  assert_true(required > 1);
  assert_int_equal(
      pg_data_proxy_request_json(NULL, 0, NULL, 0, output, required - 1), 0);
  assert_string_equal(output, "unchanged");
  assert_int_equal(
      pg_data_proxy_request_json(NULL, 0, NULL, 0, output, required), required);
  assert_string_equal(output, "{\"operation\":\"scan\"}");
}

/** Allow only the supported comparison matrix before creating request metadata.
 */
static void checks_type_pairs(void **state) {
  const struct {
    ProxyType column;
    ProxyOperator operation;
    ProxyType value;
    bool expected;
  } cases[] = {{PROXY_INT8, PROXY_EQ, PROXY_INT2, true},
               {PROXY_INT8, PROXY_GTE, PROXY_INT4, true},
               {PROXY_INT8, PROXY_NEQ_ALL, PROXY_INT8, true},
               {PROXY_BOOL, PROXY_EQ_ANY, PROXY_BOOL, true},
               {PROXY_BOOL, PROXY_GT, PROXY_BOOL, false},
               {PROXY_INT8, PROXY_EQ, PROXY_BOOL, false},
               {PROXY_INT4, PROXY_EQ, PROXY_INT4, false},
               {PROXY_UNSUPPORTED, PROXY_EQ, PROXY_INT8, false},
               {PROXY_INT8, PROXY_INVALID_OPERATOR, PROXY_INT8, false}};
  (void)state;

  for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++)
    assert_int_equal(pg_data_proxy_comparison_supported(
                         cases[i].column, cases[i].operation, cases[i].value),
                     cases[i].expected);

  assert_int_equal(pg_data_proxy_operator("not an operator"),
                   PROXY_INVALID_OPERATOR);
  assert_int_equal(pg_data_proxy_operator(NULL), PROXY_INVALID_OPERATOR);
}

/** Reject malformed ordering and preserve explicit direction and NULL
 * placement. */
static void validates_ordering_requests(void **state) {
  const struct {
    bool descending;
    bool nulls_first;
    const char *expected;
  } cases[] = {{false, false, "\"direction\":\"asc\",\"nulls\":\"last\""},
               {false, true, "\"direction\":\"asc\",\"nulls\":\"first\""},
               {true, false, "\"direction\":\"desc\",\"nulls\":\"last\""},
               {true, true, "\"direction\":\"desc\",\"nulls\":\"first\""}};
  ProxyOrder order = {.column = "flag", .type = PROXY_BOOL};
  char output[256];
  (void)state;

  for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
    order.descending = cases[i].descending;
    order.nulls_first = cases[i].nulls_first;
    assert_true(pg_data_proxy_request_json(NULL, 0, &order, 1, output,
                                           sizeof(output)) > 0);
    assert_non_null(strstr(output, cases[i].expected));
  }
  order.column = "";
  assert_int_equal(
      pg_data_proxy_request_json(NULL, 0, &order, 1, output, sizeof(output)),
      0);
  order.column = "id";
  order.type = PROXY_UNSUPPORTED;
  assert_int_equal(
      pg_data_proxy_request_json(NULL, 0, &order, 1, output, sizeof(output)),
      0);
}

/** Exercise every supported operator name through actual request encoding. */
static void encodes_supported_operators(void **state) {
  const struct {
    ProxyOperator operation;
    const char *name;
  } cases[] = {{PROXY_EQ, "eq"},           {PROXY_NEQ, "neq"},
               {PROXY_LT, "lt"},           {PROXY_LTE, "lte"},
               {PROXY_GT, "gt"},           {PROXY_GTE, "gte"},
               {PROXY_IS_NULL, "is_null"}, {PROXY_IS_NOT_NULL, "is_not_null"},
               {PROXY_EQ_ANY, "eq_any"},   {PROXY_NEQ_ALL, "neq_all"}};
  ProxyPredicate predicate = {
      .column = "id", .type = PROXY_INT8, .value.integer = 42};
  char output[256];
  (void)state;

  for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
    predicate.operation = cases[i].operation;
    assert_true(pg_data_proxy_request_json(&predicate, 1, NULL, 0, output,
                                           sizeof(output)) > 0);
    assert_non_null(strstr(output, cases[i].name));
    assert_int_equal(pg_data_proxy_operator(cases[i].name), cases[i].operation);
  }
  predicate.column = NULL;
  assert_int_equal(pg_data_proxy_request_json(&predicate, 1, NULL, 0, output,
                                              sizeof(output)),
                   0);
  predicate.column = "id";
  predicate.operation = PROXY_INVALID_OPERATOR;
  assert_int_equal(pg_data_proxy_request_json(&predicate, 1, NULL, 0, output,
                                              sizeof(output)),
                   0);
}

/** Restrict aggregate eligibility to exact supported input representations. */
static void classifies_aggregate_types(void **state) {
  const struct {
    ProxyAggregateKind function;
    ProxyType type;
    bool star;
    bool expected;
  } cases[] = {{PROXY_COUNT, PROXY_UNSUPPORTED, true, true},
               {PROXY_COUNT, PROXY_INT8, false, true},
               {PROXY_COUNT, PROXY_BOOL, false, true},
               {PROXY_SUM, PROXY_INT8, false, true},
               {PROXY_AVG, PROXY_INT8, false, true},
               {PROXY_MIN, PROXY_INT8, false, true},
               {PROXY_MAX, PROXY_INT8, false, true},
               {PROXY_MIN, PROXY_BOOL, false, false},
               {PROXY_AVG, PROXY_BOOL, false, false},
               {PROXY_COUNT, PROXY_UNSUPPORTED, false, false},
               {PROXY_SUM, PROXY_UNSUPPORTED, true, false},
               {PROXY_SUM, PROXY_INT4, false, false},
               {PROXY_INVALID_AGGREGATE, PROXY_INT8, false, false}};
  (void)state;

  for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++)
    assert_int_equal(pg_data_proxy_aggregate_supported(
                         cases[i].function, cases[i].type, cases[i].star),
                     cases[i].expected);

  assert_int_equal(pg_data_proxy_aggregate(NULL), PROXY_INVALID_AGGREGATE);
  assert_int_equal(pg_data_proxy_aggregate("sum); SELECT 1"),
                   PROXY_INVALID_AGGREGATE);
  assert_int_equal(pg_data_proxy_aggregate("avg"), PROXY_AVG);
}

/** Encode complete aggregate requests and reject partial or undersized states.
 */
static void encodes_aggregate_requests(void **state) {
  const ProxyGroup groups[] = {{.column = "flag", .type = PROXY_BOOL}};
  ProxyAggregate aggregates[] = {
      {.function = PROXY_COUNT},
      {.function = PROXY_SUM, .column = "id", .type = PROXY_INT8}};
  const char *expected =
      "{\"operation\":\"aggregate\",\"group_by\":[{\"column\":\"flag\","
      "\"type\":\"boolean\"}],\"aggregates\":[{\"function\":\"count\"},{"
      "\"function\":\"sum\",\"column\":\"id\",\"type\":\"bigint\"}]}";
  char output[512] = "unchanged";
  size_t required;
  (void)state;

  required =
      pg_data_proxy_aggregate_json(NULL, 0, groups, 1, aggregates, 2, NULL, 0);
  assert_int_equal(required, strlen(expected) + 1);
  assert_int_equal(pg_data_proxy_aggregate_json(NULL, 0, groups, 1, aggregates,
                                                2, output, required - 1),
                   0);
  assert_string_equal(output, "unchanged");
  assert_int_equal(pg_data_proxy_aggregate_json(NULL, 0, groups, 1, aggregates,
                                                2, output, required),
                   required);
  assert_string_equal(output, expected);
  assert_int_equal(pg_data_proxy_aggregate_json(NULL, 0, groups, 1, NULL, 0,
                                                output, sizeof(output)),
                   0);
  aggregates[1].type = PROXY_BOOL;
  assert_int_equal(pg_data_proxy_aggregate_json(NULL, 0, groups, 1, aggregates,
                                                2, output, sizeof(output)),
                   0);
  aggregates[1].type = PROXY_INT8;
  assert_true(pg_data_proxy_aggregate_json(NULL, 0, NULL, 0, aggregates, 2,
                                           output, sizeof(output)) > 0);
  assert_non_null(strstr(output, "\"group_by\":[]"));
}

/** Run the backend-free wire protocol suite. */
int pg_data_proxy_wire_tests(void) {
  const struct CMUnitTest tests[] = {
      cmocka_unit_test(encodes_exact_request),
      cmocka_unit_test(preserves_null_and_empty_arrays),
      cmocka_unit_test(rejects_invalid_requests),
      cmocka_unit_test(checks_type_pairs),
      cmocka_unit_test(validates_ordering_requests),
      cmocka_unit_test(encodes_supported_operators),
      cmocka_unit_test(classifies_aggregate_types),
      cmocka_unit_test(encodes_aggregate_requests)};
  return cmocka_run_group_tests(tests, NULL, NULL);
}
