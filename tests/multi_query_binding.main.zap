# Offline test for list-valued httpQuery members (`HttpBinding.multi_query`).
#
# An AWS `list`-typed `httpQuery` member renders as its key repeated once per
# element (`k=v1&k=v2`). The generated aws-codegen clients populate a
# `dict[str, list[str]] multi_query` on the binding and the binding signer folds
# those pairs into the SigV4 CanonicalQueryString alongside the single-valued
# `query` — sorted by encoded key then encoded value and percent-encoded,
# byte-identically to `url.canonical_query`. See aws-core/src/binding.zap
# (`binding_canonical_query`, `binding_sign_mq`) and zaplang-io/aws#27.
#
# Two layers of assertions:
#   * PART A pins `binding.binding_canonical_query(query, multi_query)` directly
#     — the canonical-query string in isolation, exhaustively: empty, single-
#     only (no-op), one/several repeated members, mixing single + multi, a key
#     present in both maps, an empty-list value, percent-encoding of keys and
#     values, value-order sorting, and the key-prefix sort tie-breaks (including
#     the "a0" case that a naive `"k=v"` string sort would mis-order).
#   * PART B signs a real GET request carrying multi_query through
#     `restjson.rest_json_sign` and prints the full HTTP/1.1 bytes (golden), so
#     the repeated keys are proven to flow into both the canonical request (hence
#     the signature) and the wire request line.
#
# Fixed credentials + timestamp (AWS's published example values) make the signed
# output deterministic, pinned in tests/expected/multi_query_binding.expected.
# The core SigV4 signer is unchanged (proven byte-for-byte in sigv4_vectors /
# service_signing), and the empty-multi_query path delegates to
# `url.canonical_query`, so every existing signed vector is unaffected.

import aws_core.binding
import aws_core.core
import aws_core.restjson

# Pretty-print one canonical-query case: `label -> result`.
def show(str label, str query_result):
    print(label + " -> " + query_result)

def main():
    # ----- PART A: binding_canonical_query in isolation -----------------------
    print("### canonical query (direct) ###")

    # A1. Empty query and empty multi_query -> empty string (a no-op).
    dict[str, str] q0 = {}
    dict[str, list[str]] mq0 = {}
    show("A1 empty", binding.binding_canonical_query(q0, mq0))

    # A2. Single-valued query only, empty multi_query -> identical to the plain
    # `url.canonical_query` path (the no-op guarantee that keeps goldens stable).
    dict[str, str] q2 = {}
    q2["mode"] = "fast"
    q2["q"] = "a b"
    show("A2 single-only", binding.binding_canonical_query(q2, mq0))

    # A3. One repeated member, values given out of order -> sorted by value,
    # key repeated once per element.
    dict[str, list[str]] mq3 = {}
    mq3["id"] = ["3", "1", "2"]
    show("A3 one-member", binding.binding_canonical_query(q0, mq3))

    # A4. Several repeated members -> all pairs sorted by (key, value) together.
    dict[str, list[str]] mq4 = {}
    mq4["tag"] = ["z", "a"]
    mq4["x"] = ["1"]
    show("A4 several-members", binding.binding_canonical_query(q0, mq4))

    # A5. Mixing single `query` + `multi_query` -> merged and sorted together.
    dict[str, str] q5 = {}
    q5["m"] = "fast"
    dict[str, list[str]] mq5 = {}
    mq5["id"] = ["b", "a"]
    show("A5 mixed", binding.binding_canonical_query(q5, mq5))

    # A6. The SAME key in both `query` and `multi_query` -> every pair emitted,
    # all sorted by value.
    dict[str, str] q6 = {}
    q6["k"] = "s"
    dict[str, list[str]] mq6 = {}
    mq6["k"] = ["b", "a"]
    show("A6 same-key-both", binding.binding_canonical_query(q6, mq6))

    # A7. A key mapped to an EMPTY list emits nothing (no `k=`); other members
    # still render. multi_query is non-empty so the combined path runs.
    dict[str, list[str]] mq7 = {}
    mq7["empty"] = []
    mq7["id"] = ["1"]
    show("A7 empty-list", binding.binding_canonical_query(q0, mq7))

    # A8. Values needing percent-encoding, sorted by ENCODED value (so a `%`
    # (0x25) value sorts before an alphanumeric one).
    dict[str, list[str]] mq8 = {}
    mq8["filter"] = ["a b", "c/d", "x&y", "π"]
    show("A8 encoded-values", binding.binding_canonical_query(q0, mq8))

    # A9. A KEY needing percent-encoding.
    dict[str, list[str]] mq9 = {}
    mq9["a key"] = ["v"]
    show("A9 encoded-key", binding.binding_canonical_query(q0, mq9))

    # A10. Key-prefix sort tie-break: "a" sorts before "ab" (a shorter key is
    # less). Split across single + multi to exercise the merge.
    dict[str, str] q10 = {}
    q10["a"] = "1"
    dict[str, list[str]] mq10 = {}
    mq10["ab"] = ["2"]
    show("A10 prefix-tie", binding.binding_canonical_query(q10, mq10))

    # A11. The adversarial key-prefix case: "a" vs "a0". The key "a" is a prefix
    # of "a0", so "a" must sort first — but the encoded-pair separator is `=`
    # (0x3D), which is GREATER than a digit (0x30), so a naive sort of joined
    # "key=value" strings would wrongly order "a0=y" before "a=x". The binding's
    # order-preserving separator keeps "a=x" first.
    dict[str, list[str]] mq11 = {}
    mq11["a"] = ["x"]
    mq11["a0"] = ["y"]
    show("A11 prefix-digit", binding.binding_canonical_query(q0, mq11))

    # A12. Same key, many values, with values that are key-prefixes of each
    # other ("v" before "v0" before "v1") -> value sort uses the same shorter-
    # is-less tie-break.
    dict[str, list[str]] mq12 = {}
    mq12["p"] = ["v1", "v", "v0"]
    show("A12 value-prefix", binding.binding_canonical_query(q0, mq12))

    # ----- PART B: a real signed GET request carrying multi_query -------------
    print("### rest-json GET with multi_query (signed) ###")
    auto creds = core.credentials(
        "AKIDEXAMPLE",
        "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY",
    )
    auto region = "us-east-1"
    auto service = "execute-api"
    auto host = "example.execute-api.us-east-1.amazonaws.com"
    auto amz_date = "20150830T123600Z"
    auto date_stamp = "20150830"

    dict[str, str] b_query = {}
    b_query["mode"] = "fast"
    dict[str, list[str]] b_multi = {}
    b_multi["id"] = ["b", "a"]
    b_multi["tag"] = ["x y", "z"]
    auto plan = binding.HttpBinding(
        method="GET",
        path_template="/items",
        labels={},
        greedy_labels={},
        query=b_query,
        multi_query=b_multi,
        headers={},
        prefix_header_prefix="",
        prefix_headers={},
        payload_kind=binding.PayloadKind.Empty,
        body="",
        content_type="",
        is_raw_bytes=False,
        raw_body=bytes(),
    )
    # No document body (GET): sign the empty-body binding directly.
    print(
        restjson.rest_json_sign(
            creds,
            plan,
            service,
            region,
            host,
            amz_date,
            date_stamp,
        ),
    )
